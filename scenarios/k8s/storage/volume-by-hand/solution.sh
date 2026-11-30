#!/usr/bin/env bash
# Reference solution for k8s/storage/volume-by-hand. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: v1
kind: PersistentVolume
metadata:
  name: ledger-archive
spec:
  capacity:
    storage: 1Gi
  accessModes:
    - ReadOnlyMany
  persistentVolumeReclaimPolicy: Retain
  storageClassName: manual
  hostPath:
    path: /var/lib/ledger/archive
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: archive-data
  namespace: ledger
spec:
  storageClassName: manual
  volumeName: ledger-archive
  accessModes:
    - ReadOnlyMany
  resources:
    requests:
      storage: 1Gi
EOF
kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Bound pvc/archive-data --timeout=60s

# The Deployment has no volumes and its container no mounts, so both lists
# are added whole.
kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-archive --type=json -p='[
  {"op": "add", "path": "/spec/template/spec/volumes", "value": [
    {"name": "archive", "persistentVolumeClaim": {"claimName": "archive-data", "readOnly": true}}]},
  {"op": "add", "path": "/spec/template/spec/containers/0/volumeMounts", "value": [
    {"name": "archive", "mountPath": "/var/lib/phoenix/archive", "readOnly": true}]}
]'
kubectl -n "$NS" rollout status deploy/phoenix-archive --timeout=150s

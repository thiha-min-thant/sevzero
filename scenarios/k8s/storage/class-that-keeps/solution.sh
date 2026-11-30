#!/usr/bin/env bash
# Reference solution for k8s/storage/class-that-keeps. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: ledger-retain
provisioner: rancher.io/local-path
reclaimPolicy: Retain
volumeBindingMode: WaitForFirstConsumer
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: audit-log
  namespace: ledger
spec:
  storageClassName: ledger-retain
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: 1Gi
EOF
# The Pod that was waiting for the claim is scheduled, which is what the
# provisioner waits for; then the claim binds and the Pod starts.
kubectl -n "$NS" rollout status deploy/phoenix-audit --timeout=170s
kubectl --request-timeout=20s get pv

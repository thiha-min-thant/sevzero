#!/usr/bin/env bash
# Reference solution for k8s/storage/claim-for-the-journal: the claim, the
# volume swapped for it, and one more pod to show that the journal holds.
# Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ledger-archive
  namespace: ledger
spec:
  accessModes: ["ReadWriteOnce"]
  storageClassName: standard
  resources:
    requests:
      storage: 1Gi
EOF
# The pod has one volume, archive; it becomes the claim.
kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-archive --type=json \
  -p '[{"op":"replace","path":"/spec/template/spec/volumes/0","value":{"name":"archive","persistentVolumeClaim":{"claimName":"ledger-archive"}}}]'
kubectl -n "$NS" rollout status deploy/phoenix-archive --timeout=120s
# Let the first pod on the claim write a few entries, then replace it.
sleep 6
kubectl --request-timeout=60s -n "$NS" rollout restart deploy/phoenix-archive
kubectl -n "$NS" rollout status deploy/phoenix-archive --timeout=90s

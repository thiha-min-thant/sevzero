#!/usr/bin/env bash
# Reference fix: recreate the claim with a class this cluster provides.
# The claim is recreated while no pod references it.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl -n ledger scale deploy/phoenix-store --replicas=0
kubectl -n ledger wait --for=delete pod -l app=phoenix-store --timeout=120s || true
kubectl -n ledger delete pvc ledger-data --timeout=120s
kubectl apply -f - <<'YAML'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ledger-data
  namespace: ledger
spec:
  accessModes: ["ReadWriteOnce"]
  storageClassName: standard
  resources:
    requests:
      storage: 1Gi
YAML
kubectl -n ledger scale deploy/phoenix-store --replicas=1
kubectl -n ledger rollout status deploy/phoenix-store --timeout=180s

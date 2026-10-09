#!/usr/bin/env bash
# Reference fix: the request was a thousand times too large (Gi for Mi).
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl -n ledger set resources deploy/phoenix-batch \
  --requests=cpu=100m,memory=64Mi --limits=cpu=500m,memory=128Mi
kubectl -n ledger rollout status deploy/phoenix-batch --timeout=120s

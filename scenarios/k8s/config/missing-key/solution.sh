#!/usr/bin/env bash
# Reference fix: ask for the key by the name the ConfigMap uses.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl -n ledger patch deploy phoenix-api --type=json \
  -p='[{"op": "replace", "path": "/spec/template/spec/containers/0/env/0/valueFrom/configMapKeyRef/key", "value": "log_level"}]'
kubectl -n ledger rollout status deploy/phoenix-api --timeout=120s

for _ in $(seq 1 20); do
  if kubectl -n ledger logs deploy/phoenix-api --tail=1 2>/dev/null | grep 'LOG_LEVEL=info' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: the container did not log the expected value" >&2
exit 1

#!/usr/bin/env bash
# Reference fix: correct the Service selector.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl -n ledger patch svc phoenix-api -p '{"spec":{"selector":{"app":"phoenix-api"}}}'

for _ in $(seq 1 30); do
  if kubectl -n ledger logs deploy/phoenix-web --tail=1 2>/dev/null | grep 'ok: phoenix-api answered' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: phoenix-web did not recover" >&2
exit 1

#!/usr/bin/env bash
# Reference fix: correct the Service selector.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl -n ledger patch svc ledger-api -p '{"spec":{"selector":{"app":"ledger-api"}}}'

for _ in $(seq 1 30); do
  if kubectl -n ledger logs deploy/ledger-web --tail=1 2>/dev/null | grep -q 'ok: ledger-api answered'; then
    exit 0
  fi
  sleep 3
done
echo "solution: ledger-web did not recover" >&2
exit 1

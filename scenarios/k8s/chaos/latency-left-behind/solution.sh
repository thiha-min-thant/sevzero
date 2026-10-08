#!/usr/bin/env bash
# Reference fix: remove the leftover game-day experiment through Chaos Mesh's
# own interface. Deleting the NetworkChaos lets its finalizer unwind the tc
# rules in the ledger-api pod before the object goes; Chaos Mesh and the
# ledger Deployments are not touched. Then wait until ledger-web is fast.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl -n gameday delete networkchaos gameday-api-delay --timeout=90s

for _ in $(seq 1 20); do
  if kubectl --request-timeout=30s -n ledger logs deploy/ledger-web --tail=3 2>/dev/null \
    | awk '$2 == "ok" && $3 + 0 < 1000 { n++ } END { exit !(NR == 3 && n == 3) }'; then
    exit 0
  fi
  sleep 3
done
echo "solution: ledger-web did not recover" >&2
kubectl --request-timeout=30s -n ledger logs deploy/ledger-web --tail=5 >&2 || true
exit 1

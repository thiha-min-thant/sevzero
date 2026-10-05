#!/usr/bin/env bash
# Applies the manifests and waits until ledger-web reports the failure.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR"

kubectl apply -f manifests/
kubectl -n ledger rollout status deploy/ledger-api --timeout=180s

for _ in $(seq 1 60); do
  if kubectl -n ledger logs deploy/ledger-web --tail=5 2>/dev/null | grep -q 'unreachable'; then
    exit 0
  fi
  sleep 3
done
echo "setup: ledger-web never reported the failure" >&2
kubectl -n ledger get pods >&2 || true
exit 1

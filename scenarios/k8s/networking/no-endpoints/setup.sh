#!/usr/bin/env bash
# Applies the manifests and waits until phoenix-web reports the failure.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR"

kubectl apply -f manifests/
kubectl -n ledger rollout status deploy/phoenix-api --timeout=180s

for _ in $(seq 1 60); do
  if kubectl -n ledger logs deploy/phoenix-web --tail=5 2>/dev/null | grep 'unreachable' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "setup: phoenix-web never reported the failure" >&2
kubectl -n ledger get pods >&2 || true
exit 1

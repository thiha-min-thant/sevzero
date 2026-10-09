#!/usr/bin/env bash
# Applies the manifests and waits for the container config error.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR"

kubectl apply -f manifests/

for _ in $(seq 1 60); do
  reason=$(kubectl -n ledger get pods -l app=phoenix-api -o jsonpath='{.items[0].status.containerStatuses[0].state.waiting.reason}' 2>/dev/null || true)
  if [ "$reason" = "CreateContainerConfigError" ]; then
    exit 0
  fi
  sleep 2
done
echo "setup: expected CreateContainerConfigError (got: ${reason:-none})" >&2
kubectl -n ledger describe pods -l app=phoenix-api >&2 || true
exit 1

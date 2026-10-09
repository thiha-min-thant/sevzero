#!/usr/bin/env bash
# Applies the manifests and waits for the pod to run (but not become Ready).
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR"

kubectl apply -f manifests/

phase=""
for _ in $(seq 1 90); do
  phase=$(kubectl -n ledger get pods -l app=phoenix-web -o jsonpath='{.items[0].status.phase}' 2>/dev/null || true)
  if [ "$phase" = "Running" ]; then
    break
  fi
  sleep 2
done
if [ "$phase" != "Running" ]; then
  echo "setup: phoenix-web pod did not reach Running (phase: ${phase:-none})" >&2
  kubectl -n ledger describe pods -l app=phoenix-web >&2 || true
  exit 1
fi

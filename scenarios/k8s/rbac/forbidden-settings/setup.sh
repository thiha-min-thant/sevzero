#!/usr/bin/env bash
# Applies the broken manifests and waits for the ledger-api pod to be
# scheduled and running. It must not become Ready: that is the exercise.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR"

kubectl apply -f manifests/

phase=""
for _ in $(seq 1 90); do
  phase=$(kubectl -n ledger get pods -l app=ledger-api -o jsonpath='{.items[0].status.phase}' 2>/dev/null || true)
  if [ "$phase" = "Running" ]; then
    break
  fi
  sleep 2
done
if [ "$phase" != "Running" ]; then
  echo "setup: ledger-api pod did not reach Running (phase: ${phase:-none})" >&2
  kubectl -n ledger get pods >&2 || true
  kubectl -n ledger describe pods -l app=ledger-api >&2 || true
  exit 1
fi

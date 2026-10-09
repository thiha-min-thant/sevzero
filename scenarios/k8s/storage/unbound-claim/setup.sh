#!/usr/bin/env bash
# Applies the manifests and confirms the claim stays Pending.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR"

kubectl apply -f manifests/

for _ in $(seq 1 30); do
  pod_phase=$(kubectl -n ledger get pods -l app=phoenix-store -o jsonpath='{.items[0].status.phase}' 2>/dev/null || true)
  pvc_phase=$(kubectl -n ledger get pvc ledger-data -o jsonpath='{.status.phase}' 2>/dev/null || true)
  if [ "$pod_phase" = "Pending" ] && [ "$pvc_phase" = "Pending" ]; then
    exit 0
  fi
  sleep 2
done
echo "setup: expected a Pending pod and claim (pod: ${pod_phase:-none}, pvc: ${pvc_phase:-none})" >&2
exit 1

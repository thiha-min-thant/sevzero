#!/usr/bin/env bash
# Applies the manifests and waits until the ReplicaSet has recorded the
# quota rejection.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR"

kubectl apply -f manifests/

for _ in $(seq 1 30); do
  if kubectl -n ledger get events --field-selector reason=FailedCreate -o jsonpath='{.items[*].message}' 2>/dev/null | grep 'exceeded quota' >/dev/null; then
    exit 0
  fi
  sleep 2
done
echo "setup: the quota rejection was not recorded" >&2
kubectl -n ledger get events >&2 || true
exit 1

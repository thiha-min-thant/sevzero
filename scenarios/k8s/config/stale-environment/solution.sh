#!/usr/bin/env bash
# Reference capture for k8s/config/stale-environment: read the environment
# of the container that is still running with the previous token. Prints
# the flag as the last line; sev validate hands it to check.sh.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

# shellcheck disable=SC2016
flag=$(kubectl --request-timeout=20s -n "$NS" exec deploy/phoenix-api -- sh -c 'printf %s "$SETTLEMENT_BATCH_TOKEN"')
if [ -z "$flag" ]; then
  echo "solution: the container has no SETTLEMENT_BATCH_TOKEN" >&2
  kubectl -n "$NS" get pods -l app=phoenix-api >&2 || true
  exit 1
fi
echo "$flag"

#!/usr/bin/env bash
# Reference fix for k8s/extensions/never-scheduled: one more rule in the
# operator's Role, for the status subresource. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" patch role wren-operator --type=json -p='[
  {"op": "add", "path": "/rules/-", "value":
    {"apiGroups": ["ledger.internal"], "resources": ["reportschedules/status"], "verbs": ["patch"]}}
]'
# The operator tries again every five seconds.
for _ in $(seq 1 30); do
  phases=$(kubectl --request-timeout=20s -n "$NS" get reportschedules -o jsonpath='{range .items[*]}{.status.phase} {end}' 2>/dev/null || true)
  if [ "$phases" = "Scheduled Scheduled " ]; then
    kubectl --request-timeout=20s -n "$NS" get reportschedules
    exit 0
  fi
  sleep 3
done
echo "solution: the operator did not record the status" >&2
kubectl --request-timeout=20s -n "$NS" logs deploy/wren-operator --tail=5 >&2 || true
exit 1

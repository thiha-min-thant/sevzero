#!/usr/bin/env bash
# Reference solution for k8s/probes/restart-when-stuck: the two probes, then
# the minute it takes for the bug to show and the kubelet to act. Used only by
# sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-importer --type=strategic -p '{
  "spec": {"template": {"spec": {"containers": [{
    "name": "importer",
    "startupProbe": {"exec": {"command": ["/opt/phoenix/bin/started"]}, "periodSeconds": 5, "failureThreshold": 12},
    "livenessProbe": {"exec": {"command": ["/opt/phoenix/bin/alive"]}, "periodSeconds": 5, "failureThreshold": 3}
  }]}}}
}'
kubectl -n "$NS" rollout status deploy/phoenix-importer --timeout=90s

for _ in $(seq 1 40); do
  restarts=$(kubectl --request-timeout=20s -n "$NS" get pods -l app=phoenix-importer \
    -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}' 2>/dev/null || true)
  if [ "${restarts:-0}" -ge 1 ] 2>/dev/null; then
    kubectl -n "$NS" rollout status deploy/phoenix-importer --timeout=45s
    exit 0
  fi
  sleep 3
done
echo "solution: the importer was never restarted" >&2
exit 1

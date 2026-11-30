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

# Done when the pod that runs now has been restarted and is ready again. Both
# come from the pod's own status in one read: the Deployment's status lags a
# moment behind it and would still call the pod available just after the
# restart.
for _ in $(seq 1 50); do
  state=$(kubectl --request-timeout=20s -n "$NS" get pods -l app=phoenix-importer \
    -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.status.containerStatuses[0].restartCount}{"|"}{.status.containerStatuses[0].ready}{"\n"}{end}' 2>/dev/null | grep '^|' | head -n 1 || true)
  case "$state" in
    '|'[1-9]*'|true') exit 0 ;;
  esac
  sleep 3
done
echo "solution: the importer was not restarted and ready again in time (last seen: ${state:-nothing})" >&2
exit 1

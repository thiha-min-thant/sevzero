#!/usr/bin/env bash
# Reference solution for k8s/security/restricted-namespace: bring wren-agent
# up to the standard first, then switch the policy on. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger
k() { kubectl --request-timeout=60s "$@"; }

k -n "$NS" patch deploy wren-agent --type=strategic -p '{
  "spec": {"template": {"spec": {
    "securityContext": {
      "runAsNonRoot": true, "runAsUser": 1000, "runAsGroup": 1000,
      "seccompProfile": {"type": "RuntimeDefault"}
    },
    "containers": [{
      "name": "agent",
      "securityContext": {"allowPrivilegeEscalation": false, "capabilities": {"drop": ["ALL"]}}
    }]
  }}}
}'
kubectl -n "$NS" rollout status deploy/wren-agent --timeout=120s

k label namespace "$NS" --overwrite \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/warn=restricted \
  pod-security.kubernetes.io/audit=restricted

# The replaced pod counts as a pod of the namespace until it is gone.
for _ in $(seq 1 20); do
  pods=$(k -n "$NS" get pods -l app=wren-agent -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)
  case "$pods" in
    *' '*) sleep 3 ;;
    *) exit 0 ;;
  esac
done
echo "solution: wren-agent still has more than one pod" >&2
exit 1

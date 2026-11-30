#!/usr/bin/env bash
# Reference solution for k8s/security/runs-as-root. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-reporter --type=strategic -p '{
  "spec": {"template": {"spec": {
    "securityContext": {
      "runAsNonRoot": true, "runAsUser": 10001, "runAsGroup": 10001,
      "seccompProfile": {"type": "RuntimeDefault"}
    },
    "volumes": [{"name": "scratch", "emptyDir": {}}],
    "containers": [{
      "name": "reporter",
      "securityContext": {
        "runAsUser": 10001,
        "allowPrivilegeEscalation": false,
        "readOnlyRootFilesystem": true,
        "capabilities": {"drop": ["ALL"]}
      },
      "volumeMounts": [{"name": "scratch", "mountPath": "/tmp/phoenix"}]
    }]
  }}}
}'
kubectl -n "$NS" rollout status deploy/phoenix-reporter --timeout=120s

for _ in $(seq 1 20); do
  if kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-reporter --tail=1 2>/dev/null | grep 'heartbeat written as uid 10001' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: the heartbeat is not written as uid 10001" >&2
kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-reporter --tail=5 >&2 || true
exit 1

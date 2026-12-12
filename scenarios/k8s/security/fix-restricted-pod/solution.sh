#!/usr/bin/env bash
# Reference solution for k8s/security/fix-restricted-pod. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-api --type=strategic -p '{
  "spec": {
    "template": {
      "spec": {
        "securityContext": {
          "runAsNonRoot": true,
          "runAsUser": 1000,
          "runAsGroup": 1000,
          "seccompProfile": {
            "type": "RuntimeDefault"
          }
        },
        "containers": [
          {
            "name": "server",
            "securityContext": {
              "allowPrivilegeEscalation": false,
              "readOnlyRootFilesystem": true,
              "capabilities": {
                "drop": ["ALL"]
              }
            }
          }
        ]
      }
    }
  }
}'

kubectl --request-timeout=60s -n "$NS" rollout status deploy/phoenix-api --timeout=120s

last=""
for _ in $(seq 1 30); do
  last=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)
  case "$last" in
    *' api=ok(phoenix-api-'*')') exit 0 ;;
  esac
  sleep 2
done
echo "solution: phoenix-web did not reach expected state; latest: ${last:-none}" >&2
exit 1

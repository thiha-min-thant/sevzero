#!/usr/bin/env bash
# Reference solution for k8s/gateway/canary-by-weight: two rules in the one
# route. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" patch httproute phoenix-api --type=merge -p '{
  "spec": {"rules": [
    {
      "matches": [{"headers": [{"type": "Exact", "name": "x-release", "value": "canary"}]}],
      "backendRefs": [{"name": "phoenix-api-canary", "port": 8080}]
    },
    {
      "backendRefs": [
        {"name": "phoenix-api", "port": 8080, "weight": 90},
        {"name": "phoenix-api-canary", "port": 8080, "weight": 10}
      ]
    }
  ]}
}'

# Wait until the header caller has eight canary answers in a row and the
# plain caller has met the canary at least once.
for _ in $(seq 1 50); do
  qa=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-qa --tail=8 2>/dev/null | grep -c 'edge=ok(phoenix-api-canary-' || true)
  web=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=60 2>/dev/null | grep -c 'edge=ok(phoenix-api-canary-' || true)
  if [ "$qa" -eq 8 ] && [ "$web" -ge 1 ]; then
    exit 0
  fi
  sleep 3
done
echo "solution: the callers do not see the new rules (qa: $qa of 8, web: $web of 60)" >&2
kubectl --request-timeout=20s -n "$NS" describe httproute phoenix-api >&2 || true
exit 1

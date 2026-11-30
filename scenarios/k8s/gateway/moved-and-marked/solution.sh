#!/usr/bin/env bash
# Reference solution for k8s/gateway/moved-and-marked: the route applied
# again with a filter on its rule and a second rule. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: phoenix-api
  namespace: ledger
spec:
  parentRefs:
    - name: phoenix-edge
  hostnames:
    - edge.ledger.internal
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /reports
      filters:
        - type: RequestRedirect
          requestRedirect:
            hostname: reports.ledger.internal
            statusCode: 301
    - filters:
        - type: ResponseHeaderModifier
          responseHeaderModifier:
            set:
              - name: X-Ledger-Edge
                value: phoenix-edge
      backendRefs:
        - name: phoenix-api
          port: 8080
EOF

for _ in $(seq 1 30); do
  last=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)
  case "$last" in
    *' marked=phoenix-edge reports=301>http://reports.ledger.internal/reports/q3') exit 0 ;;
    *' marked=phoenix-edge reports=301>http://reports.ledger.internal:80/reports/q3') exit 0 ;;
  esac
  sleep 3
done
echo "solution: phoenix-web does not see the header and the redirect: ${last:-no line}" >&2
kubectl --request-timeout=20s -n "$NS" describe httproute phoenix-api >&2 || true
exit 1

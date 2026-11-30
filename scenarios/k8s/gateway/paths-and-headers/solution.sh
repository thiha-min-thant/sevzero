#!/usr/bin/env bash
# Reference solution for k8s/gateway/paths-and-headers. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: phoenix-paths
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
            value: /api
      filters:
        - type: URLRewrite
          urlRewrite:
            path:
              type: ReplacePrefixMatch
              replacePrefixMatch: /
        - type: RequestHeaderModifier
          requestHeaderModifier:
            set:
              - name: X-Ledger-Edge
                value: phoenix-edge
      backendRefs:
        - name: phoenix-api
          port: 8080
    - matches:
        - path:
            type: PathPrefix
            value: /archive
          method: GET
      filters:
        - type: URLRewrite
          urlRewrite:
            path:
              type: ReplacePrefixMatch
              replacePrefixMatch: /
      backendRefs:
        - name: phoenix-archive
          port: 8080
EOF

for _ in $(seq 1 30); do
  last=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)
  case "$last" in
    *' api=ok(phoenix-api-'*') header=ok(phoenix-edge) archive=ok(phoenix-archive-'*') post=404 other=404') exit 0 ;;
  esac
  sleep 3
done
echo "solution: phoenix-web does not see the routes: ${last:-no line}" >&2
kubectl --request-timeout=20s -n "$NS" describe httproute phoenix-paths >&2 || true
exit 1

#!/usr/bin/env bash
# Reference solution for k8s/gateway/match-and-mirror: update HTTPRoute
# phoenix-api with separate header and query match entries to phoenix-beta
# and a RequestMirror filter to phoenix-shadow on the default rule. Used only
# by sev validate.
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
        - headers:
            - type: Exact
              name: X-Ledger-Channel
              value: beta
        - queryParams:
            - type: Exact
              name: preview
              value: "true"
      backendRefs:
        - name: phoenix-beta
          port: 8080
    - filters:
        - type: RequestMirror
          requestMirror:
            backendRef:
              name: phoenix-shadow
              port: 8080
      backendRefs:
        - name: phoenix-api
          port: 8080
EOF

for _ in $(seq 1 30); do
  last=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)
  case "$last" in
    *' base=ok(phoenix-api-'*') hdr=ok(phoenix-beta-'*') hdr_other=ok(phoenix-api-'*') qry=ok(phoenix-beta-'*') qry_other=ok(phoenix-api-'*')')
      if kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-shadow --since=15s 2>/dev/null | grep 'GET /hostname$' >/dev/null; then
        exit 0
      fi
      ;;
  esac
  sleep 3
done
echo "solution: phoenix-web or phoenix-shadow did not see the expected routing/mirroring: ${last:-no line}" >&2
kubectl --request-timeout=20s -n "$NS" describe httproute phoenix-api >&2 || true
exit 1

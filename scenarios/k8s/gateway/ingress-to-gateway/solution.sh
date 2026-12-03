#!/usr/bin/env bash
# Reference solution for k8s/gateway/ingress-to-gateway: migrate Ingress
# phoenix-legacy to Gateway phoenix-edge and HTTPRoute phoenix-app. Used only
# by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: phoenix-edge
  namespace: ledger
spec:
  gatewayClassName: nginx
  listeners:
    - name: https
      protocol: HTTPS
      port: 443
      hostname: app.ledger.internal
      tls:
        mode: Terminate
        certificateRefs:
          - kind: Secret
            name: app-ledger-internal-tls
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: phoenix-app
  namespace: ledger
spec:
  parentRefs:
    - name: phoenix-edge
  hostnames:
    - app.ledger.internal
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /api
      backendRefs:
        - name: phoenix-api
          port: 8080
    - matches:
        - path:
            type: Exact
            value: /archive/status
      backendRefs:
        - name: phoenix-archive
          port: 8080
EOF

kubectl -n "$NS" wait --for=condition=Programmed gateway/phoenix-edge --timeout=120s

for _ in $(seq 1 30); do
  if kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null \
    | grep -E ' api=ok\(phoenix-api-.*\) api_sub=ok\(phoenix-api-.*\) archive=ok\(phoenix-archive-.*\) archive_sub=404 other_path=404 other_host=(404|000)$' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: phoenix-web is not served as expected through phoenix-edge" >&2
kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=3 >&2 || true
kubectl --request-timeout=20s -n "$NS" describe gateway phoenix-edge >&2 || true
kubectl --request-timeout=20s -n "$NS" describe httproute phoenix-app >&2 || true
exit 1

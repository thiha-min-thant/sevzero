#!/usr/bin/env bash
# Reference solution for k8s/gateway/expose-the-api. Used only by sev
# validate.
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
    - name: http
      protocol: HTTP
      port: 80
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: phoenix-api
  namespace: ledger
spec:
  parentRefs:
    - name: phoenix-edge
  hostnames:
    - api.ledger.internal
  rules:
    - backendRefs:
        - name: phoenix-api
          port: 8080
EOF
kubectl -n "$NS" wait --for=condition=Programmed gateway/phoenix-edge --timeout=120s

for _ in $(seq 1 15); do
  if kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null | grep 'api=ok(phoenix-api-.*) other=404' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: phoenix-web does not get through the edge" >&2
kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=3 >&2 || true
kubectl --request-timeout=20s -n "$NS" get gateway,httproute,pods,svc >&2 || true
exit 1

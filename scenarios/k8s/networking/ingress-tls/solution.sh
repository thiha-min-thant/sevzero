#!/usr/bin/env bash
# Reference solution for k8s/networking/ingress-tls. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: phoenix-ingress
  namespace: ledger
spec:
  ingressClassName: nginx
  tls:
    - hosts:
        - api.ledger.internal
      secretName: api-ledger-internal-tls
  rules:
    - host: api.ledger.internal
      http:
        paths:
          - path: /hostname
            pathType: Prefix
            backend:
              service:
                name: phoenix-api
                port:
                  number: 8080
EOF

last=""
for _ in $(seq 1 40); do
  last=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)
  case "$last" in
    *' https=ok(phoenix-api-'*') other_path=404 other_host=404'|*' https=ok(phoenix-api-'*') other_path=404 other_host=000')
      exit 0 ;;
  esac
  sleep 3
done
echo "solution: phoenix-web did not reach expected state; latest: ${last:-none}" >&2
kubectl --request-timeout=20s -n "$NS" describe ingress phoenix-ingress >&2 || true
exit 1

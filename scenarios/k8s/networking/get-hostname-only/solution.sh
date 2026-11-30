#!/usr/bin/env bash
# Reference solution for k8s/networking/get-hostname-only. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: api-http
  namespace: ledger
spec:
  endpointSelector:
    matchLabels:
      app: phoenix-api
  ingress:
    - fromEndpoints:
        - matchLabels:
            app: phoenix-web
      toPorts:
        - ports:
            - port: "8080"
              protocol: TCP
          rules:
            http:
              - method: GET
                path: /hostname
EOF

for _ in $(seq 1 40); do
  web=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)
  reporter=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-reporter --tail=1 2>/dev/null || true)
  case "$web|$reporter" in
    *'hostname=200 shell=403 post=403|'*'hostname=000 shell=000 post=000') exit 0 ;;
  esac
  sleep 3
done
echo "solution: the callers do not see the policy (web: $web; reporter: $reporter)" >&2
kubectl --request-timeout=20s -n "$NS" describe ciliumnetworkpolicy api-http >&2 || true
exit 1

#!/usr/bin/env bash
# Reference solution for k8s/observability/http-flows. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

hubble() {
  kubectl --request-timeout=30s -n kube-system exec ds/cilium -c cilium-agent -- hubble "$@"
}

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: api-http-flows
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
              - method: GET
                path: /healthz
EOF

web=""
reporter=""
for _ in $(seq 1 40); do
  web=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)
  reporter=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-reporter --tail=1 2>/dev/null || true)
  case "$web|$reporter" in
    *'hostname=200 healthz=200 post=403 clientip=403|'*'hostname=000')
      flows=$(hubble observe --protocol http --to-namespace "$NS" --to-label app=phoenix-api --since 30s -o jsonpb 2>/dev/null || true)
      if printf '%s\n' "$flows" | grep '"verdict":"FORWARDED"' | grep '"method":"GET"' | grep '/hostname"' >/dev/null \
        && printf '%s\n' "$flows" | grep '"verdict":"FORWARDED"' | grep '"method":"GET"' | grep '/healthz"' >/dev/null \
        && printf '%s\n' "$flows" | grep '"verdict":"DROPPED"' | grep '"method":"POST"' | grep '/hostname"' >/dev/null \
        && printf '%s\n' "$flows" | grep '"verdict":"DROPPED"' | grep '"method":"GET"' | grep '/clientip"' >/dev/null; then
        exit 0
      fi
      ;;
  esac
  sleep 3
done
echo "solution: policy or Hubble HTTP flows not observed (web: $web; reporter: $reporter)" >&2
kubectl --request-timeout=20s -n "$NS" describe ciliumnetworkpolicy api-http-flows >&2 || true
hubble observe --protocol http --to-namespace "$NS" --last 10 >&2 || true
exit 1

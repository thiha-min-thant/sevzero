#!/usr/bin/env bash
# Reference solution for k8s/observability/trace-through-the-edge:
# 1. Configure OTLP/gRPC export to wren-otel.wren.svc.cluster.local:4317 on
#    NginxProxy nginx-gateway-proxy-config in nginx-gateway (merge patch keeps
#    spec.kubernetes untouched).
# 2. Create ObservabilityPolicy phoenix-api-tracing in ledger targeting
#    HTTPRoute phoenix-api with strategy: ratio, ratio: 100, context: propagate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
k() { kubectl --request-timeout=60s "$@"; }

k -n nginx-gateway patch nginxproxies nginx-gateway-proxy-config --type=merge -p '{
  "spec": {
    "telemetry": {
      "exporter": {
        "endpoint": "wren-otel.wren.svc.cluster.local:4317"
      }
    }
  }
}' >/dev/null

k apply -f - >/dev/null <<'EOF'
apiVersion: gateway.nginx.org/v1alpha2
kind: ObservabilityPolicy
metadata:
  name: phoenix-api-tracing
  namespace: ledger
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
      name: phoenix-api
  tracing:
    strategy: ratio
    ratio: 100
    context: propagate
EOF

# Wait for the policy to be programmed and for traces to flow to both
# phoenix-api (seen by phoenix-web) and wren-otel.
for _ in $(seq 1 30); do
  prog=$(k -n ledger get observabilitypolicies phoenix-api-tracing \
    -o jsonpath='{.status.ancestors[*].conditions[?(@.type=="Programmed")].status}' 2>/dev/null || true)
  case " $prog " in
    *" True "*) break ;;
  esac
  sleep 2
done

for _ in $(seq 1 30); do
  if k -n ledger logs deploy/phoenix-web --tail=3 2>/dev/null \
    | grep -E 'fresh=00-[0-9a-f]{32}-[0-9a-f]{16}-01 ' >/dev/null \
    && k -n wren logs deploy/wren-otel --tail=100 2>/dev/null \
    | grep 'Trace ID' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: tracing did not become active in time" >&2
exit 1

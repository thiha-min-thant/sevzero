#!/usr/bin/env bash
# Reference solution for k8s/gateway/llm-inference-routing: creates
# InferencePool phoenix-llm-large, HTTPRoute phoenix-llm-large, and
# RateLimitPolicy phoenix-llm-large-limit in namespace ledger.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
k() { kubectl --request-timeout=60s "$@"; }

cat <<'EOF' | k apply -f - >/dev/null
apiVersion: inference.networking.k8s.io/v1
kind: InferencePool
metadata:
  name: phoenix-llm-large
  namespace: ledger
spec:
  selector:
    matchLabels:
      app: phoenix-llm-large
  targetPorts:
    - number: 8080
  endpointPickerRef:
    name: phoenix-epp-large
    port:
      number: 9002
    failureMode: FailOpen
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: phoenix-llm-large
  namespace: ledger
spec:
  parentRefs:
    - name: phoenix-edge
  hostnames:
    - llm.ledger.internal
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /v1/reasoning
          headers:
            - type: Exact
              name: X-Model-Tier
              value: large
      filters:
        - type: URLRewrite
          urlRewrite:
            path:
              type: ReplaceFullPath
              replaceFullPath: /hostname
      backendRefs:
        - group: inference.networking.k8s.io
          kind: InferencePool
          name: phoenix-llm-large
          port: 8080
---
apiVersion: gateway.nginx.org/v1alpha1
kind: RateLimitPolicy
metadata:
  name: phoenix-llm-large-limit
  namespace: ledger
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
      name: phoenix-llm-large
  rateLimit:
    rejectCode: 429
    local:
      rules:
        - key: $binary_remote_addr
          rate: 1r/s
          burst: 1
          noDelay: true
EOF

for _ in $(seq 1 30); do
  last=$(k -n ledger logs deploy/phoenix-web --tail=1 2>/dev/null || true)
  case "$last" in
    *' fast=ok(phoenix-llm-fast-'*') fast_burst=ok:4,429:0,err:0 other=fail(404) large=ok(phoenix-llm-large-'*') large_burst=ok:'*',429:'[1-4]',err:0') exit 0 ;;
  esac
  sleep 3
done

echo "solution: phoenix-web did not observe expected routing and 429 rate limiting in time" >&2
exit 1

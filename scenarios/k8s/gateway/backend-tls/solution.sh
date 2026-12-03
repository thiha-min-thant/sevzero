#!/usr/bin/env bash
# Reference solution for k8s/gateway/backend-tls: create BackendTLSPolicy
# phoenix-api-tls targeting Service phoenix-api with hostname
# api-backend.ledger.internal and CA ConfigMap ledger-backend-ca. Used only by
# sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger
k() { kubectl --request-timeout=60s "$@"; }

cat <<'EOF' | k apply -f - >/dev/null
apiVersion: gateway.networking.k8s.io/v1
kind: BackendTLSPolicy
metadata:
  name: phoenix-api-tls
  namespace: ledger
spec:
  targetRefs:
    - group: ""
      kind: Service
      name: phoenix-api
  validation:
    hostname: api-backend.ledger.internal
    caCertificateRefs:
      - group: ""
        kind: ConfigMap
        name: ledger-backend-ca
EOF

for _ in $(seq 1 40); do
  lines=$(k -n "$NS" logs deploy/phoenix-web --tail=2 2>/dev/null || true)
  n=0
  while IFS= read -r line; do
    case "$line" in
      *" api=ok(phoenix-api-"*")") n=$(( n + 1 )) ;;
    esac
  done <<EOT
$lines
EOT
  if [ "$n" -eq 2 ]; then
    exit 0
  fi
  sleep 3
done

echo "solution: phoenix-web did not receive HTTP 200 after applying BackendTLSPolicy" >&2
k -n "$NS" describe backendtlspolicy phoenix-api-tls >&2 || true
k -n "$NS" logs deploy/phoenix-web --tail=5 >&2 || true
exit 1

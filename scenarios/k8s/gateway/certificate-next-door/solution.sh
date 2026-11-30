#!/usr/bin/env bash
# Reference fix for k8s/gateway/certificate-next-door: the namespace that
# owns the Secret grants Gateways in ledger that one Secret. Used only by
# sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1beta1
kind: ReferenceGrant
metadata:
  name: ledger-edge-certificate
  namespace: ledger-certs
spec:
  from:
    - group: gateway.networking.k8s.io
      kind: Gateway
      namespace: ledger
  to:
    - group: ""
      kind: Secret
      name: api-ledger-internal-tls
EOF

for _ in $(seq 1 40); do
  if kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null | grep 'https=ok(phoenix-api-.*) http=ok' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: phoenix-web is not served on https" >&2
kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=3 >&2 || true
kubectl --request-timeout=20s -n "$NS" describe gateway phoenix-edge >&2 || true
exit 1

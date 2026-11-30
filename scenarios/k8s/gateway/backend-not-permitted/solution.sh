#!/usr/bin/env bash
# Reference fix for k8s/gateway/backend-not-permitted: a ReferenceGrant in
# the Service's namespace, for the one Service. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1beta1
kind: ReferenceGrant
metadata:
  name: ledger-routes-to-archive
  namespace: ledger-db
spec:
  from:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
      namespace: ledger
  to:
    - group: ""
      kind: Service
      name: phoenix-archive
EOF

for _ in $(seq 1 30); do
  if kubectl --request-timeout=20s -n ledger logs deploy/phoenix-web --tail=1 2>/dev/null | grep 'edge=ok(phoenix-archive-' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: phoenix-web is still not served" >&2
kubectl --request-timeout=20s -n ledger describe httproute phoenix-archive >&2 || true
exit 1

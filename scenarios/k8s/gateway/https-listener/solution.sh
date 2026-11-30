#!/usr/bin/env bash
# Reference solution for k8s/gateway/https-listener: a second listener on the
# same Gateway. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" patch gateway phoenix-edge --type=json -p '[
  {"op": "add", "path": "/spec/listeners/-", "value": {
    "name": "https",
    "protocol": "HTTPS",
    "port": 443,
    "hostname": "api.ledger.internal",
    "tls": {"mode": "Terminate", "certificateRefs": [{"kind": "Secret", "name": "api-ledger-internal-tls"}]}
  }}
]'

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

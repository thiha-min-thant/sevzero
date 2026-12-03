#!/usr/bin/env bash
# Reference solution for k8s/gateway/expired-certificate: copy the renewed
# tls.crt and tls.key from api-ledger-internal-tls-next into
# api-ledger-internal-tls without touching Gateway phoenix-edge. Used only
# by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

crt=$(kubectl --request-timeout=20s -n "$NS" get secret api-ledger-internal-tls-next -o jsonpath='{.data.tls\.crt}')
key=$(kubectl --request-timeout=20s -n "$NS" get secret api-ledger-internal-tls-next -o jsonpath='{.data.tls\.key}')

kubectl --request-timeout=60s -n "$NS" patch secret api-ledger-internal-tls --type=merge \
  -p "{\"data\":{\"tls.crt\":\"$crt\",\"tls.key\":\"$key\"}}" >/dev/null

for _ in $(seq 1 30); do
  last=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)
  case "$last" in
    *'https=ok(phoenix-api-'*') http=ok') exit 0 ;;
  esac
  sleep 3
done
echo "solution: phoenix-web never saw verified HTTPS recover: ${last:-no line}" >&2
kubectl --request-timeout=20s -n "$NS" describe gateway phoenix-edge >&2 || true
exit 1

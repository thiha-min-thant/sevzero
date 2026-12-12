#!/usr/bin/env bash
# Reference solution for k8s/networking/broken-ingress-route. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" patch ingress phoenix-ingress --type=json -p='[
  {"op":"replace","path":"/spec/rules/0/http/paths/0/backend/service/name","value":"phoenix-api"},
  {"op":"replace","path":"/spec/rules/0/http/paths/0/backend/service/port/number","value":8080}
]'

last=""
for _ in $(seq 1 40); do
  last=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)
  case "$last" in
    *' http=ok(phoenix-api-'*') other_path=404 other_host=404')
      exit 0 ;;
  esac
  sleep 3
done
echo "solution: phoenix-web did not reach expected state; latest: ${last:-none}" >&2
kubectl --request-timeout=20s -n "$NS" describe ingress phoenix-ingress >&2 || true
exit 1

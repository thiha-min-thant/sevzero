#!/usr/bin/env bash
# Reference fix for k8s/networking/one-in-three: narrow the Service's
# selector to the stable track. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" patch svc phoenix-api \
  -p '{"spec":{"selector":{"app":"phoenix-api","track":"stable"}}}'

for _ in $(seq 1 40); do
  recent=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=8 2>/dev/null || true)
  if [ "$(printf '%s\n' "$recent" | grep -c 'ok: phoenix-api answered')" -eq 8 ]; then
    exit 0
  fi
  sleep 3
done
echo "solution: phoenix-web did not recover" >&2
exit 1

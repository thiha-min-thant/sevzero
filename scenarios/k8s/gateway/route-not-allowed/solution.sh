#!/usr/bin/env bash
# Reference fix for k8s/gateway/route-not-allowed: opt the namespace in with
# the label the listener selects on. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl --request-timeout=60s label namespace ledger wren.internal/edge=enabled

for _ in $(seq 1 30); do
  if kubectl --request-timeout=20s -n ledger logs deploy/phoenix-web --tail=1 2>/dev/null | grep 'edge=ok(phoenix-api-' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: phoenix-web is still not served" >&2
kubectl --request-timeout=20s -n ledger describe httproute phoenix-api >&2 || true
exit 1

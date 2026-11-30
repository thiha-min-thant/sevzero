#!/usr/bin/env bash
# Reference fix for k8s/dns/node-resolver: give the pod template the DNS
# policy pods have. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-reporter --type=merge \
  -p '{"spec":{"template":{"spec":{"dnsPolicy":"ClusterFirst"}}}}'
kubectl -n "$NS" rollout status deploy/phoenix-reporter --timeout=120s

for _ in $(seq 1 15); do
  if kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-reporter --tail=1 2>/dev/null | grep 'ok: pulled from' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: phoenix-reporter did not recover" >&2
exit 1

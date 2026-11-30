#!/usr/bin/env bash
# Reference fix for k8s/rbac/token-for-one: the reporter's pod template asks
# for the token itself, which takes precedence over the account's setting.
# Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-reporter --type=merge \
  -p '{"spec":{"template":{"spec":{"automountServiceAccountToken":true}}}}'
kubectl -n "$NS" rollout status deploy/phoenix-reporter --timeout=120s
for _ in $(seq 1 30); do
  if kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-reporter --tail=1 2>/dev/null | grep 'list pods in ledger: http 200' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: phoenix-reporter is not answered" >&2
kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-reporter --tail=3 >&2 || true
exit 1

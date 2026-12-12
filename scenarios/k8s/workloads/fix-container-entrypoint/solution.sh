#!/usr/bin/env bash
# Reference solution for k8s/workloads/fix-container-entrypoint. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-batch --type=json -p='[
  {"op":"replace","path":"/spec/template/spec/containers/0/command","value":["/agnhost"]},
  {"op":"replace","path":"/spec/template/spec/containers/0/args","value":["netexec","--http-port=8080"]}
]'

kubectl --request-timeout=60s -n "$NS" rollout status deploy/phoenix-batch --timeout=120s

last=""
for _ in $(seq 1 30); do
  last=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)
  case "$last" in
    *' batch=ok(phoenix-batch-'*')') exit 0 ;;
  esac
  sleep 2
done
echo "solution: phoenix-web did not reach expected state; latest: ${last:-none}" >&2
exit 1

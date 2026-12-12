#!/usr/bin/env bash
# Reference solution for k8s/workloads/diagnose-crash-logs. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" set env deploy/phoenix-importer LEDGER_MODE=strict
kubectl --request-timeout=60s -n "$NS" rollout status deploy/phoenix-importer --timeout=120s

last=""
for _ in $(seq 1 20); do
  last=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-importer --tail=2 2>/dev/null || true)
  case "$last" in
    *'INFO phoenix-importer: ready mode=strict source=settlements-feed'*) exit 0 ;;
  esac
  sleep 2
done
echo "solution: phoenix-importer did not log ready; latest: ${last:-none}" >&2
exit 1

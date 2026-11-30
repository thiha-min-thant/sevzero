#!/usr/bin/env bash
# Reference solution for k8s/scheduling/first-in-line. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s create priorityclass ledger-critical --value=100000 \
  --description="Ledger workloads that batch work makes room for"
kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-api --type=merge \
  -p '{"spec":{"template":{"spec":{"priorityClassName":"ledger-critical"}}}}'
if ! kubectl -n "$NS" rollout status deploy/phoenix-api --timeout=150s; then
  echo "solution: phoenix-api did not come up" >&2
  kubectl --request-timeout=20s -n "$NS" get pods -o wide >&2 || true
  kubectl --request-timeout=20s -n "$NS" get events --sort-by=.lastTimestamp >&2 || true
  exit 1
fi
kubectl --request-timeout=20s -n "$NS" get pods

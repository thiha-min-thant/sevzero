#!/usr/bin/env bash
# Reference solution for k8s/scheduling/drain-for-maintenance. Used only by
# sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

node=$(kubectl --request-timeout=20s get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | grep -- '-worker2$' || true)
if [ -z "$node" ]; then
  echo "solution: no node whose name ends in -worker2" >&2
  exit 1
fi
# drain cordons the node and then evicts, one request per pod; the budget
# makes it wait for a replacement before the next phoenix-api pod goes.
kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --timeout=150s
for d in phoenix-api wren-cache; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout=120s
done
kubectl --request-timeout=20s -n "$NS" get pods -o wide

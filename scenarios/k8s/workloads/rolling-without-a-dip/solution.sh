#!/usr/bin/env bash
# Reference solution for k8s/workloads/rolling-without-a-dip: the strategy
# first, then the update. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

# One patch sets the type and both bounds. It changes no pod: only a change
# of the pod template starts a rollout.
kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-api --type=merge \
  -p '{"spec":{"strategy":{"type":"RollingUpdate","rollingUpdate":{"maxUnavailable":0,"maxSurge":1}}}}'
kubectl --request-timeout=60s -n "$NS" set env deploy/phoenix-api RELEASE=2
kubectl -n "$NS" rollout status deploy/phoenix-api --timeout=150s

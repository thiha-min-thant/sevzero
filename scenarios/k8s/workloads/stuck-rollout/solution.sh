#!/usr/bin/env bash
# Reference fix for k8s/workloads/stuck-rollout: undo the rollout. Used only
# by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" rollout undo deploy/phoenix-api
kubectl -n "$NS" rollout status deploy/phoenix-api --timeout=120s

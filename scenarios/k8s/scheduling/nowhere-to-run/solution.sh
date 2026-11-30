#!/usr/bin/env bash
# Reference fix for k8s/scheduling/nowhere-to-run: the reporter tolerates the
# taint that reserves its node. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

# The template has no tolerations yet, so the list is added whole.
kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-reporter --type=json -p='[
  {"op": "add", "path": "/spec/template/spec/tolerations", "value": [
    {"key": "ledger.internal/dedicated", "operator": "Equal", "value": "reporting", "effect": "NoSchedule"}]}
]'
kubectl -n "$NS" rollout status deploy/phoenix-reporter --timeout=150s
kubectl --request-timeout=20s -n "$NS" get pods -l app=phoenix-reporter -o wide

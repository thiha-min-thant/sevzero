#!/usr/bin/env bash
# Reference fix for k8s/probes/broken-liveness-loop: point the liveness probe
# at port 8080 where the container serves /healthz, then wait for rollout.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

NS=ledger
k() { kubectl --request-timeout=20s "$@"; }

k -n "$NS" patch deploy phoenix-api --type=json \
  -p='[{"op": "replace", "path": "/spec/template/spec/containers/0/livenessProbe/httpGet/port", "value": 8080}]'
k -n "$NS" rollout status deploy/phoenix-api --timeout=120s

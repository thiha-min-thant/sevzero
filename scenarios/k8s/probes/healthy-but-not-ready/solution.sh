#!/usr/bin/env bash
# Reference fix: point the probe at the port the container listens on.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl -n ledger patch deploy phoenix-web --type=json \
  -p='[{"op": "replace", "path": "/spec/template/spec/containers/0/readinessProbe/httpGet/port", "value": 8080}]'
kubectl -n ledger rollout status deploy/phoenix-web --timeout=120s

#!/usr/bin/env bash
# Reference solution for k8s/scheduling/fast-disks-only. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-archive --type=merge -p '{"spec":{"template":{"spec":{"affinity":{"nodeAffinity":{
  "requiredDuringSchedulingIgnoredDuringExecution":{"nodeSelectorTerms":[{"matchExpressions":[
    {"key":"ledger.internal/disk","operator":"In","values":["ssd"]},
    {"key":"ledger.internal/quarantine","operator":"DoesNotExist"}]}]}}}}}}}'
if ! kubectl -n "$NS" rollout status deploy/phoenix-archive --timeout=180s; then
  echo "solution: phoenix-archive did not roll out" >&2
  kubectl --request-timeout=20s -n "$NS" get pods -o wide >&2 || true
  exit 1
fi
kubectl --request-timeout=20s -n "$NS" get pods -l app=phoenix-archive -o wide

#!/usr/bin/env bash
# Reference solution for k8s/scheduling/two-and-two: one constraint, which
# counts each revision's Pods by themselves so that the rollout it starts
# ends two and two. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

# The template has no constraints yet, so the list is added whole. Changing
# the template starts the rollout.
kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-api --type=json -p='[
  {"op": "add", "path": "/spec/template/spec/topologySpreadConstraints", "value": [
    {"maxSkew": 1, "topologyKey": "topology.kubernetes.io/zone", "whenUnsatisfiable": "DoNotSchedule",
     "labelSelector": {"matchLabels": {"app": "phoenix-api"}}, "matchLabelKeys": ["pod-template-hash"]}]}
]'
kubectl -n "$NS" rollout status deploy/phoenix-api --timeout=170s
kubectl --request-timeout=20s -n "$NS" get pods -l app=phoenix-api -o wide

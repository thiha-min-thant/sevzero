#!/usr/bin/env bash
# Reference solution for k8s/networking/stay-on-the-node. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" patch svc wren-agent --type=merge -p '{"spec":{"internalTrafficPolicy":"Local"}}'
# kube-proxy on each node needs a moment; then every collector's calls go to
# its own node's agent, and five in a row take ten seconds.
sleep 20
kubectl --request-timeout=20s -n "$NS" get pods -o wide

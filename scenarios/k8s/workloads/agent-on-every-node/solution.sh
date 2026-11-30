#!/usr/bin/env bash
# Reference solution for k8s/workloads/agent-on-every-node: the Deployment's
# pod template, taken from the manifest it was deployed from, becomes a
# DaemonSet's, with a toleration for the control plane's taint. Used only by
# sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" delete deploy wren-agent --wait=true --timeout=90s

# The same manifest with the kind changed, replicas dropped and the
# toleration added under the pod's spec.
sed -e 's/^kind: Deployment$/kind: DaemonSet/' -e '/^  replicas: 1$/d' \
  "$SEV_SCENARIO_DIR/manifests/10-wren-agent.yaml" \
  | awk '{ print } /^    spec:$/ { print "      tolerations:"; print "        - key: node-role.kubernetes.io/control-plane"; print "          operator: Exists"; print "          effect: NoSchedule" }' \
  | kubectl --request-timeout=60s apply -f -
kubectl -n "$NS" rollout status ds/wren-agent --timeout=150s
kubectl --request-timeout=20s -n "$NS" get pods -l app=wren-agent -o wide

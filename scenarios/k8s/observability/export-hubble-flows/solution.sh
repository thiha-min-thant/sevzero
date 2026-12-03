#!/usr/bin/env bash
# Reference solution for k8s/observability/export-hubble-flows: configure
# Hubble static flow export for DROPPED flows in namespace ledger in
# kube-system/cilium-config and roll DaemonSet cilium. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl --request-timeout=60s -n kube-system patch configmap cilium-config --type merge \
  -p '{"data":{"hubble-export-file-path":"/var/run/cilium/hubble/events.log","hubble-export-allowlist":"{\"source_pod\":[\"ledger/\"],\"verdict\":[\"DROPPED\"]}"}}'

kubectl --request-timeout=60s -n kube-system rollout restart ds/cilium
kubectl -n kube-system rollout status ds/cilium --timeout=150s

for _ in $(seq 1 25); do
  if kubectl --request-timeout=20s -n kube-system exec ds/cilium -c cilium-agent -- \
    sh -c 'grep "\"verdict\":\"DROPPED\"" /var/run/cilium/hubble/events.log 2>/dev/null | grep "\"namespace\":\"ledger\"" >/dev/null' 2>/dev/null; then
    exit 0
  fi
  sleep 2
done

echo "solution: /var/run/cilium/hubble/events.log did not receive dropped ledger flows" >&2
kubectl --request-timeout=20s -n kube-system logs ds/cilium -c cilium-agent --tail=30 >&2 || true
exit 1

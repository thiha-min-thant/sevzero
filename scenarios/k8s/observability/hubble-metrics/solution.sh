#!/usr/bin/env bash
# Reference solution for k8s/observability/hubble-metrics: enable Hubble
# Prometheus metrics on :9965 with dns, drop, tcp, and flow plugins carrying
# source namespace context in kube-system/cilium-config, then roll DaemonSet
# cilium. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl --request-timeout=60s -n kube-system patch configmap cilium-config --type merge \
  -p '{"data":{"hubble-metrics-server":":9965","hubble-metrics":"dns:sourceContext=namespace drop:sourceContext=namespace;destinationContext=namespace tcp:sourceContext=namespace flow:sourceContext=namespace;destinationContext=namespace"}}'

kubectl --request-timeout=60s -n kube-system rollout restart ds/cilium
kubectl -n kube-system rollout status ds/cilium --timeout=150s

node_ip=$(kubectl --request-timeout=20s get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')

for _ in $(seq 1 30); do
  body=$(kubectl --request-timeout=20s -n wren exec deploy/wren-scraper -c scraper -- curl -sS --max-time 5 "http://${node_ip}:9965/metrics" 2>/dev/null || true)
  if printf '%s\n' "$body" | grep -E '^hubble_flows_processed_total\{.*source="ledger"' >/dev/null \
    && printf '%s\n' "$body" | grep -E '^hubble_drop_total\{.*source="ledger"' >/dev/null \
    && printf '%s\n' "$body" | grep -E '^hubble_dns_queries_total\{.*source="ledger"' >/dev/null \
    && printf '%s\n' "$body" | grep -E '^hubble_tcp_flags_total\{.*source="ledger"' >/dev/null; then
    exit 0
  fi
  sleep 2
done

echo "solution: Hubble metrics endpoint did not expose all four ledger-labelled metrics" >&2
kubectl --request-timeout=20s -n kube-system logs ds/cilium -c cilium-agent --tail=30 >&2 || true
exit 1

#!/usr/bin/env bash
# Reference solution for k8s/networking/fix-kube-proxy-cidr:
# 1. Repair clusterCIDR (10.244.0.0/16) and mode (iptables) in ConfigMap
#    kube-proxy in place.
# 2. Restart DaemonSet kube-proxy and wait for rollout and live ClusterIP
#    connectivity from phoenix-web to both phoenix-api and phoenix-archive.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
k() { kubectl --request-timeout=60s "$@"; }

k -n kube-system get cm kube-proxy -o yaml \
  | sed -e 's/^\([[:space:]]*clusterCIDR:[[:space:]]*\).*$/\110.244.0.0\/16/' \
        -e 's/^\([[:space:]]*mode:[[:space:]]*\).*$/\1iptables/' \
  | k replace -f - >/dev/null

k -n kube-system rollout restart ds/kube-proxy >/dev/null
kubectl -n kube-system rollout status ds/kube-proxy --timeout=90s >/dev/null

for _ in $(seq 1 20); do
  if [ "$(k -n ledger logs deploy/phoenix-web --tail=3 2>/dev/null | grep -cE 'api=ok\(phoenix-api-[a-z0-9-]+\) archive=ok\(phoenix-archive-[a-z0-9-]+\)$' || true)" -eq 3 ]; then
    exit 0
  fi
  sleep 2
done
echo "solution: phoenix-web did not reach both phoenix-api and phoenix-archive in time" >&2
exit 1

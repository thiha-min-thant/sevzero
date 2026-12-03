#!/usr/bin/env bash
# Reference solution for k8s/networking/kube-proxy-nftables:
# 1. Update mode from iptables to nftables in ConfigMap kube-proxy in place.
# 2. Restart DaemonSet kube-proxy and wait for the rollout, nftables rules, and
#    live ClusterIP + NodePort probes.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
k() { kubectl --request-timeout=60s "$@"; }

k -n kube-system get cm kube-proxy -o yaml \
  | sed 's/^\([[:space:]]*mode:[[:space:]]*\).*$/\1nftables/' \
  | k replace -f - >/dev/null

k -n kube-system rollout restart ds/kube-proxy >/dev/null
kubectl -n kube-system rollout status ds/kube-proxy --timeout=90s >/dev/null

for _ in $(seq 1 20); do
  kp_pod=$(k -n kube-system get pods -l k8s-app=kube-proxy \
    -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | awk -F'|' '$1 == "" && $2 != "" { print $2; exit }')
  if [ -n "$kp_pod" ] \
    && k -n kube-system logs "$kp_pod" 2>/dev/null | grep 'Using nftables Proxier' >/dev/null \
    && k -n kube-system exec "$kp_pod" -- nft list table ip kube-proxy 2>/dev/null | grep 'ledger/phoenix-api-partner/' >/dev/null \
    && [ "$(k -n ledger logs deploy/phoenix-web --tail=3 2>/dev/null | grep -cE 'clusterip=ok\(phoenix-api-[a-z0-9-]+\) nodeport=ok\(phoenix-api-[a-z0-9-]+\)$' || true)" -eq 3 ]; then
    exit 0
  fi
  sleep 2
done
echo "solution: kube-proxy nftables migration did not stabilize in time" >&2
exit 1

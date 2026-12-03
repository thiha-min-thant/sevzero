#!/usr/bin/env bash
# Reference solution for k8s/networking/wireguard-between-nodes: enable Cilium
# WireGuard transparent encryption and node-to-node encryption in cilium-config,
# then roll DaemonSet cilium so all agents bring up cilium_wg0. Used only by
# sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger
k() { kubectl --request-timeout=60s "$@"; }

k -n kube-system patch configmap cilium-config --type merge \
  -p '{"data":{"enable-wireguard":"true","encrypt-node":"true"}}' >/dev/null
k -n kube-system rollout restart ds/cilium >/dev/null
kubectl -n kube-system rollout status ds/cilium --timeout=150s >/dev/null

# Wait for every agent to report WireGuard peering and for phoenix-web to
# record fresh healthy cross-node calls.
for _ in $(seq 1 30); do
  all_wg=1
  pods=$(k -n kube-system get pods -l k8s-app=cilium -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
  if [ "$(printf '%s\n' "$pods" | grep -c . || true)" -lt 3 ]; then
    all_wg=0
  else
    while IFS= read -r pod; do
      [ -n "$pod" ] || continue
      st=$(k -n kube-system exec "$pod" -c cilium-agent -- cilium-dbg encrypt status 2>/dev/null || true)
      case "$st" in
        *"Encryption: Wireguard"*"Interface: cilium_wg0"*"Number of peers: 2"*) ;;
        *) all_wg=0; break ;;
      esac
    done <<EOT
$pods
EOT
  fi
  if [ "$all_wg" -eq 1 ]; then
    lines=$(k -n "$NS" logs deploy/phoenix-web --tail=2 2>/dev/null || true)
    n=0
    while IFS= read -r line; do
      case "$line" in
        *" api=ok(phoenix-api-"*")") n=$(( n + 1 )) ;;
      esac
    done <<EOT
$lines
EOT
    if [ "$n" -eq 2 ]; then
      exit 0
    fi
  fi
  sleep 3
done

echo "solution: WireGuard or cross-node traffic did not become healthy in time" >&2
k -n kube-system get pods -l k8s-app=cilium -o wide >&2 || true
k -n "$NS" logs deploy/phoenix-web --tail=5 >&2 || true
exit 1

#!/usr/bin/env bash
# Prepares the starting state for k8s/security/block-node-metadata: a
# single-node cluster on Cilium (with policy-cidr-match-mode=pods so standard
# Kubernetes NetworkPolicy ipBlock rules also match cluster pod IPs), a mock
# host metadata server (wren-metadata) exposed at 169.254.169.254:80 via host
# PREROUTING DNAT, a platform witness (wren-probe), phoenix-api behind Service
# phoenix-api:8080, and phoenix-web probing both metadata and phoenix-api.
# Nothing is broken; the trainee creates NetworkPolicy deny-metadata-egress.
# Runs on the host with kubectl only, written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
WREN=wren
DEADLINE=$(( $(date +%s) + 270 ))
budget() {
  local want=$1 left
  left=$(( DEADLINE - $(date +%s) ))
  if [ "$left" -lt 1 ]; then left=1; fi
  if [ "$left" -lt "$want" ]; then echo "$left"; else echo "$want"; fi
}
k() { kubectl --request-timeout=60s "$@"; }
mark() { echo "setup: +$SECONDS""s $*"; }
die() {
  echo "setup: $*" >&2
  kubectl --request-timeout=10s -n "$NS" get all,networkpolicy >&2 || true
  kubectl --request-timeout=10s -n "$WREN" get all >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}
wait_log() {
  local ns=$1 deploy=$2 pattern=$3 tries=$4 i=0
  while [ "$i" -lt "$tries" ]; do
    if [ "$(date +%s)" -ge "$DEADLINE" ]; then return 1; fi
    if k -n "$ns" logs "deploy/$deploy" --tail=2 2>/dev/null | grep -E "$pattern" >/dev/null; then return 0; fi
    sleep 3
    i=$(( i + 1 ))
  done
  return 1
}

ADDON="$SEV_SCENARIO_DIR/../../_addons/cilium"
[ -f "$ADDON/install.sh" ] || die "the Cilium add-on is not at $ADDON; this scenario needs scenarios/k8s/_addons beside its topic directory"
# shellcheck source=/dev/null
. "$ADDON/install.sh"

install_cilium "$ADDON"

# Enable CIDR matching against pod IPs so standard Kubernetes NetworkPolicy
# ipBlock rules (0.0.0.0/0 except 169.254.169.254/32) keep pod-to-pod traffic
# to phoenix-api working alongside explicit DNS rules.
k -n kube-system patch configmap cilium-config --type merge \
  -p '{"data":{"policy-cidr-match-mode":"pods"}}' >/dev/null \
  || cilium_die "could not enable policy-cidr-match-mode=pods in cilium-config"
kubectl -n kube-system rollout restart ds/cilium >/dev/null \
  || cilium_die "could not restart Cilium after updating cilium-config"
kubectl -n kube-system rollout status ds/cilium --timeout="$(budget 150)s" >/dev/null \
  || cilium_die "Cilium did not become ready after enabling policy-cidr-match-mode=pods"

# Route 169.254.169.254:80 in host PREROUTING to wren-metadata on host port
# 18080. Cilium evaluates pod egress NetworkPolicy at the pod veth before host
# PREROUTING runs, so excluding 169.254.169.254/32 blocks phoenix-web while
# leaving wren-probe and host metadata routing intact.
NODE_IP=$(k get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}') || cilium_die "could not read node IP"
NODE_IP=${NODE_IP%% *}
[ -n "$NODE_IP" ] || cilium_die "node InternalIP is empty"
k -n kube-system exec ds/cilium -c cilium-agent -- sh -c "
  set -e
  iptables -t nat -I PREROUTING 1 -d 169.254.169.254/32 -p tcp --dport 80 -j DNAT --to-destination $NODE_IP:18080
" >/dev/null || cilium_die "could not install 169.254.169.254 DNAT rule"

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create namespaces"
k apply -f manifests/10-wren-metadata.yaml -f manifests/20-phoenix-api.yaml -f manifests/21-phoenix-web.yaml >/dev/null \
  || die "could not apply workloads"
k -n "$NS" annotate deploy phoenix-api phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag ledger Deployments"
k -n "$WREN" annotate deploy wren-metadata wren-probe "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag wren Deployments"

for target in "$WREN/wren-metadata" "$WREN/wren-probe" "$NS/phoenix-api" "$NS/phoenix-web"; do
  ns=${target%%/*}
  d=${target##*/}
  kubectl -n "$ns" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || cilium_die "$target did not roll out"
done

wait_log "$WREN" wren-probe 'metadata=200$' 30 || cilium_die "wren-probe is not reaching 169.254.169.254"
wait_log "$NS" phoenix-web 'metadata=200 api=200$' 30 || cilium_die "phoenix-web is not getting 200 from both metadata and phoenix-api at start"
mark "metadata endpoint active on 169.254.169.254:80; phoenix-web currently leaks metadata (metadata=200 api=200)"

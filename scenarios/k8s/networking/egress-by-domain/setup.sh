#!/usr/bin/env bash
# Prepares the starting state for k8s/networking/egress-by-domain: a cluster on
# Cilium, CoreDNS resolving partner/vendor domains to RFC 5737 external
# addresses routed on the host to wren-partner, and two callers in ledger whose
# egress is wide open. Nothing is broken; the trainee writes the
# CiliumNetworkPolicy. Runs on the host with kubectl only, written for bash 3.2.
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
  kubectl --request-timeout=10s -n "$NS" get all >&2 || true
  kubectl --request-timeout=10s -n "$WREN" get all >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}
hash_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$SEV_NONCE" "$1" | sha256sum)
  else
    digest=$(printf '%s:%s' "$SEV_NONCE" "$1" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}
wait_log() {
  local deploy=$1 pattern=$2 tries=$3 i=0
  while [ "$i" -lt "$tries" ]; do
    if [ "$(date +%s)" -ge "$DEADLINE" ]; then return 1; fi
    if k -n "$NS" logs "deploy/$deploy" --tail=2 2>/dev/null | grep -E "$pattern" >/dev/null; then return 0; fi
    sleep 3
    i=$(( i + 1 ))
  done
  return 1
}

ADDON="$SEV_SCENARIO_DIR/../../_addons/cilium"
[ -f "$ADDON/install.sh" ] || die "the Cilium add-on is not at $ADDON; this scenario needs scenarios/k8s/_addons beside its topic directory"
# shellcheck source=/dev/null
. "$ADDON/install.sh"

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create the namespaces"
k apply -f manifests/10-wren-partner.yaml -f manifests/20-phoenix-reporter.yaml -f manifests/21-phoenix-web.yaml >/dev/null \
  || die "could not apply the workloads"
k -n "$NS" annotate deploy phoenix-reporter phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the ledger Deployments"
k -n "$WREN" annotate deploy wren-partner "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag wren-partner"

install_cilium "$ADDON"

# Route RFC 5737 TEST-NET-2 partner/vendor addresses in host PREROUTING to
# wren-partner on port 18080. Because these IPs are not Kubernetes Services or
# Cilium endpoints, Cilium treats them as external (world/FQDN) identities and
# enforces toFQDNs on them before host routing delivers allowed connections.
NODE_IP=$(k get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}') || cilium_die "could not read node IP"
NODE_IP=${NODE_IP%% *}
[ -n "$NODE_IP" ] || cilium_die "node InternalIP is empty"
k -n kube-system exec ds/cilium -c cilium-agent -- sh -c "
  set -e
  iptables -t nat -I PREROUTING 1 -d 198.51.100.10/32 -p tcp --dport 8080 -j DNAT --to-destination $NODE_IP:18080
  iptables -t nat -I PREROUTING 1 -d 198.51.100.10/32 -p tcp --dport 9090 -j DNAT --to-destination $NODE_IP:18080
  iptables -t nat -I PREROUTING 1 -d 198.51.100.11/32 -p tcp --dport 8080 -j DNAT --to-destination $NODE_IP:18080
  iptables -t nat -I PREROUTING 1 -d 198.51.100.20/32 -p tcp --dport 8080 -j DNAT --to-destination $NODE_IP:18080
  iptables -t nat -I PREROUTING 1 -d 198.51.100.30/32 -p tcp --dport 8080 -j DNAT --to-destination $NODE_IP:18080
" >/dev/null || cilium_die "could not install external endpoint DNAT rules"

# Add partner.internal and vendor.internal zones to CoreDNS so the scenario is
# completely self-contained without public internet dependencies.
BASE_COREFILE=$(k -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}') || cilium_die "could not read CoreDNS Corefile"
case "$BASE_COREFILE" in
  *'kubernetes cluster.local'*) ;;
  *) cilium_die "the cluster Corefile is not the one kubeadm writes; refusing to edit it" ;;
esac
COREFILE=$(printf '%s\n\npartner.internal:53 {\n    errors\n    hosts {\n        198.51.100.10 rates.feeds.partner.internal\n        198.51.100.11 quotes.feeds.partner.internal\n        198.51.100.20 admin.partner.internal\n    }\n}\n\nvendor.internal:53 {\n    errors\n    hosts {\n        198.51.100.30 status.vendor.internal\n    }\n}\n' "$BASE_COREFILE")
k -n kube-system create configmap coredns --from-literal=Corefile="$COREFILE" --dry-run=client -o yaml \
  | k -n kube-system replace -f - >/dev/null || cilium_die "could not update CoreDNS ConfigMap"
k -n kube-system rollout restart deploy/coredns >/dev/null || cilium_die "could not restart CoreDNS"
kubectl -n kube-system rollout status deploy/coredns --timeout="$(budget 120)s" >/dev/null || cilium_die "CoreDNS did not come back"

corefile_live=$(k -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}') || cilium_die "could not re-read Corefile"
k annotate namespace "$NS" "ledger.internal/corefile=$(hash_of "$corefile_live")" --overwrite >/dev/null \
  || cilium_die "could not record Corefile hash"

kubectl -n "$WREN" rollout status deploy/wren-partner --timeout="$(budget 120)s" >/dev/null || cilium_die "wren-partner did not roll out"
for d in phoenix-reporter phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || cilium_die "$d did not roll out"
done

wait_log phoenix-reporter 'rates8080=200 quotes8080=200 rates9090=200 admin=200 vendor=200' 30 \
  || cilium_die "phoenix-reporter is not getting 200 for all five endpoints"
wait_log phoenix-web 'vendor=200' 20 \
  || cilium_die "phoenix-web is not reaching status.vendor.internal"
mark "all partner and vendor domains resolve and return 200 to phoenix-reporter and phoenix-web"

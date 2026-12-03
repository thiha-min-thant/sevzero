#!/usr/bin/env bash
# Prepares the starting state for k8s/networking/pod-cidr-split: a three-node
# cluster on Cilium (ipam.mode=kubernetes) with 10.250.0.0/16 split into a /24
# PodCIDR per node, phoenix-archive and phoenix-web-a on the first worker, and
# phoenix-web-b on the quarantined -worker2 node. Nothing is broken; the
# trainee writes the ipBlock NetworkPolicy. Runs on the host with kubectl only,
# written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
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
  kubectl --request-timeout=10s get nodes -o wide >&2 || true
  kubectl --request-timeout=10s -n "$NS" get all -o wide >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}
sha256_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | sha256sum)
  else
    digest=$(printf '%s' "$1" | shasum -a 256)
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

# Wait for both worker nodes to register with the API server before installing
# Cilium so install_cilium waits for all three nodes to become Ready.
WORKERS=""
for _ in $(seq 1 30); do
  WORKERS=$(k get nodes -l '!node-role.kubernetes.io/control-plane' --sort-by=.metadata.name -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
  if [ "$(printf '%s\n' "$WORKERS" | grep -c .)" = "2" ]; then break; fi
  sleep 2
done
[ "$(printf '%s\n' "$WORKERS" | grep -c .)" = "2" ] || die "expected two worker nodes, found: $WORKERS"
WORKER1=$(printf '%s\n' "$WORKERS" | sed -n '1p')
WORKER2=$(printf '%s\n' "$WORKERS" | sed -n '2p')
case "$WORKER2" in
  *-worker2) ;;
  *) die "expected second worker name to end in -worker2, got: $WORKER2 (first: $WORKER1)" ;;
esac

install_cilium "$ADDON"

# Enable CIDR matching against pod IPs in Cilium so Kubernetes NetworkPolicy
# ipBlock rules apply to pod-to-pod traffic across per-node PodCIDRs.
k -n kube-system patch configmap cilium-config --type merge \
  -p '{"data":{"policy-cidr-match-mode":"pods"}}' >/dev/null \
  || cilium_die "could not enable policy-cidr-match-mode=pods in cilium-config"
kubectl -n kube-system rollout restart ds/cilium >/dev/null \
  || cilium_die "could not restart Cilium after updating cilium-config"
kubectl -n kube-system rollout status ds/cilium --timeout="$(budget 150)s" >/dev/null \
  || cilium_die "Cilium did not become ready after enabling policy-cidr-match-mode=pods"

WORKER1_CIDR=$(k get node "$WORKER1" -o jsonpath='{.spec.podCIDR}') || die "could not read PodCIDR of $WORKER1"
WORKER2_CIDR=$(k get node "$WORKER2" -o jsonpath='{.spec.podCIDR}') || die "could not read PodCIDR of $WORKER2"
case "$WORKER1_CIDR|$WORKER2_CIDR" in
  10.250.*.0/24'|'10.250.*.0/24) ;;
  *) die "expected /24 PodCIDRs from 10.250.0.0/16 (got $WORKER1=$WORKER1_CIDR, $WORKER2=$WORKER2_CIDR)" ;;
esac
[ "$WORKER1_CIDR" != "$WORKER2_CIDR" ] || die "workers share PodCIDR $WORKER1_CIDR"

# Confirm CiliumNode reflects the node's Kubernetes IPAM PodCIDR.
for _ in $(seq 1 15); do
  cn_cidr=$(k get ciliumnode "$WORKER2" -o jsonpath='{.spec.ipam.podCIDRs[0]}' 2>/dev/null || true)
  if [ "$cn_cidr" = "$WORKER2_CIDR" ]; then break; fi
  sleep 2
done
[ "${cn_cidr:-}" = "$WORKER2_CIDR" ] || cilium_die "CiliumNode $WORKER2 podCIDRs (${cn_cidr:-empty}) does not match Node spec.podCIDR ($WORKER2_CIDR)"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
for f in manifests/10-phoenix-archive.yaml manifests/20-phoenix-web-a.yaml manifests/21-phoenix-web-b.yaml; do
  sed -e "s/__WORKER1__/$WORKER1/g" -e "s/__WORKER2__/$WORKER2/g" "$f" | k apply -f - >/dev/null \
    || die "could not apply $f"
done

# Tag the Deployments once (generation becomes 2) and record a non-forgeable
# hash of the quarantined worker and its PodCIDR on the namespace.
k -n "$NS" annotate deploy phoenix-archive phoenix-web-a phoenix-web-b "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"
k annotate namespace "$NS" "ledger.internal/instance=$SEV_NONCE" \
  "ledger.internal/quarantined=$(sha256_of "$SEV_NONCE:$WORKER2:$WORKER2_CIDR")" --overwrite >/dev/null \
  || die "could not tag namespace $NS"

for d in phoenix-archive phoenix-web-a phoenix-web-b; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done

wait_log phoenix-web-a 'archive=open' 30 || cilium_die "phoenix-web-a cannot reach phoenix-archive at start"
wait_log phoenix-web-b 'archive=open' 30 || cilium_die "phoenix-web-b cannot reach phoenix-archive at start"
mark "workloads ready ($WORKER1=$WORKER1_CIDR, quarantined $WORKER2=$WORKER2_CIDR); both callers reach phoenix-archive"

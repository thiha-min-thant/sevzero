#!/usr/bin/env bash
# Prepares the starting state for k8s/networking/clusterwide-policy-tier:
# a cluster on Cilium with platform service wren-control in wren, tenant
# allow-all NetworkPolicies in ledger and gameday, and three callers that
# all currently reach their targets. Nothing is broken; the trainee writes
# the cluster-wide deny policy. Runs on the host with kubectl only, written
# for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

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
  for ns in wren ledger gameday; do
    echo "--- $ns" >&2
    kubectl --request-timeout=10s -n "$ns" get all,networkpolicy >&2 || true
    kubectl --request-timeout=10s -n "$ns" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 10 >&2 || true
  done
  exit 1
}
# wait_log NS DEPLOY PATTERN TRIES: true once one of the client's last two log
# lines matches, checked every 3 s and never past the deadline.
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

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create the namespaces"
k apply -f manifests/10-wren-control.yaml -f manifests/15-wren-ops.yaml \
  -f manifests/20-phoenix-api.yaml -f manifests/25-phoenix-web.yaml \
  -f manifests/30-phoenix-drill.yaml -f manifests/40-tenant-policies.yaml >/dev/null \
  || die "could not apply the workloads and tenant policies"

# Tag the Deployments once so check.sh verifies identity (nonce) and
# untouched spec (generation 2), and tag both tenant allow-all policies.
k -n wren annotate deploy wren-control wren-ops "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments in wren"
k -n ledger annotate deploy phoenix-api phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments in ledger"
k -n gameday annotate deploy phoenix-drill "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployment in gameday"
k -n ledger annotate networkpolicy tenant-allow-all "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag tenant-allow-all in ledger"
k -n gameday annotate networkpolicy tenant-allow-all "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag tenant-allow-all in gameday"

install_cilium "$ADDON"
kubectl wait --for=condition=Established --timeout="$(budget 60)s" \
  crd/ciliumclusterwidenetworkpolicies.cilium.io >/dev/null \
  || cilium_die "the CiliumClusterwideNetworkPolicy kind was not registered"

for target in wren/wren-control wren/wren-ops ledger/phoenix-api ledger/phoenix-web gameday/phoenix-drill; do
  ns=${target%%/*}
  d=${target##*/}
  kubectl -n "$ns" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$target did not roll out"
done

wait_log wren wren-ops 'control=open' 30 || cilium_die "wren-ops cannot reach wren-control at start"
wait_log ledger phoenix-web 'api=ok control=open' 30 || cilium_die "phoenix-web cannot reach phoenix-api and wren-control at start"
wait_log gameday phoenix-drill 'control=open' 30 || cilium_die "phoenix-drill cannot reach wren-control at start"
mark "all three callers reach wren-control and phoenix-web reaches phoenix-api"

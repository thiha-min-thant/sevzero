#!/usr/bin/env bash
# Prepares the starting state for k8s/observability/export-hubble-flows: a
# single-node kind cluster on Cilium with Hubble enabled (flow export off),
# allowed + dropped traffic in ledger, and dropped drill traffic in gameday.
# Runs on the host with kubectl only, written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
GD=gameday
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
  kubectl --request-timeout=10s -n "$GD" get all >&2 || true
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

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create the namespaces"
k apply -f manifests/10-phoenix-api.yaml -f manifests/20-phoenix-web.yaml -f manifests/40-gameday.yaml >/dev/null \
  || die "could not apply the workloads"
# One annotation update per Deployment so metadata.generation is 2.
k -n "$NS" annotate deploy phoenix-api phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag ledger Deployments"
k -n "$GD" annotate deploy wren-target wren-probe "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag gameday Deployments"

install_cilium "$ADDON"

k apply -f manifests/30-api-ingress.yaml -f manifests/41-target-ingress.yaml >/dev/null \
  || die "could not apply the CiliumNetworkPolicies"
# Annotating a custom resource leaves its metadata.generation at 1.
k -n "$NS" annotate ciliumnetworkpolicy api-ingress "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag api-ingress"
k -n "$GD" annotate ciliumnetworkpolicy target-ingress "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag target-ingress"

for d in phoenix-api phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done
for d in wren-target wren-probe; do
  kubectl -n "$GD" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done

wait_log "$NS" phoenix-web 'api=200 legacy=000' 30 || cilium_die "phoenix-web is not seeing 200 on 8080 and 000 on 9090"
wait_log "$GD" wren-probe 'drill=000' 30 || cilium_die "wren-probe is not seeing 000 on 9091"

seen_ledger=0
seen_gameday=0
for _ in $(seq 1 25); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if [ "$seen_ledger" -eq 0 ] && hubble observe --verdict DROPPED --to-port 9090 --last 5 2>/dev/null | grep 9090 >/dev/null; then
    seen_ledger=1
  fi
  if [ "$seen_gameday" -eq 0 ] && hubble observe --verdict DROPPED --to-port 9091 --last 5 2>/dev/null | grep 9091 >/dev/null; then
    seen_gameday=1
  fi
  if [ "$seen_ledger" -eq 1 ] && [ "$seen_gameday" -eq 1 ]; then
    mark "Hubble observes allowed and dropped flows in ledger and dropped flows in gameday; flow export is off"
    exit 0
  fi
  sleep 3
done
hubble observe --verdict DROPPED --last 10 >&2 || true
cilium_die "Hubble did not record the expected dropped flows (ledger=$seen_ledger gameday=$seen_gameday)"

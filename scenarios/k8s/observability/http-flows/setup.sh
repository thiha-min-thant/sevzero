#!/usr/bin/env bash
# Prepares the starting state for k8s/observability/http-flows: a cluster on
# Cilium with Hubble, phoenix-api serving HTTP on 8080, and two callers with
# no L7 HTTP policy yet so Hubble sees only L3/L4 flows. Nothing is broken;
# the trainee writes the policy to enable L7 HTTP flow visibility and
# restrict methods/paths. Runs on the host with kubectl only, written for
# bash 3.2.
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
  kubectl --request-timeout=10s -n "$NS" get all >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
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

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k apply -f manifests/10-phoenix-api.yaml -f manifests/20-phoenix-web.yaml -f manifests/21-phoenix-reporter.yaml >/dev/null \
  || die "could not apply the workloads"
# The nonce on a Deployment lets check.sh tell the deployed object from a
# recreated look-alike; this is its only update, so metadata.generation is 2.
k -n "$NS" annotate deploy phoenix-api phoenix-web phoenix-reporter "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"
install_cilium "$ADDON"
for d in phoenix-api phoenix-web phoenix-reporter; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done
wait_log phoenix-web 'hostname=200 healthz=200 post=200 clientip=200' 30 \
  || cilium_die "phoenix-web is not getting 200 for all four requests"
wait_log phoenix-reporter 'hostname=200' 30 \
  || cilium_die "phoenix-reporter is not getting 200"

if hubble observe --protocol http --to-namespace "$NS" --last 5 2>/dev/null | grep '/hostname' >/dev/null; then
  cilium_die "Hubble already shows HTTP flows before any L7 policy was applied"
fi
mark "callers get 200 on every request and Hubble records no HTTP flows yet"

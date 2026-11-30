#!/usr/bin/env bash
# Plants the incident for k8s/gateway/backend-not-permitted: a route in one
# namespace that sends to a Service in another, with no ReferenceGrant.
# Waits for the SYMPTOM: the route's references are reported as not resolved
# and phoenix-web gets an error through the edge. Runs on the host with
# kubectl only, written for bash 3.2.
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
# wait_log DEPLOY PATTERN TRIES: true once one of the client's last two log
# lines matches, checked every 3 s and never past the deadline.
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

ADDON="$SEV_SCENARIO_DIR/../../_addons/gateway-api"
[ -f "$ADDON/install.sh" ] || die "the Gateway API add-on is not at $ADDON; this scenario needs scenarios/k8s/_addons beside its topic directory"
# shellcheck source=/dev/null
. "$ADDON/install.sh"

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create the namespaces"
k apply -f manifests/10-phoenix-archive.yaml -f manifests/11-phoenix-vault.yaml -f manifests/20-phoenix-web.yaml >/dev/null \
  || die "could not apply the workloads"
# The nonce on a Deployment lets check.sh tell the deployed object from a
# recreated look-alike; this is its only update, so metadata.generation is 2.
k -n ledger-db annotate deploy phoenix-archive phoenix-vault "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the archive team's Deployments"
k -n "$NS" annotate deploy phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag phoenix-web"
install_gateway_api "$ADDON"

k apply -f manifests/30-wren-edge.yaml >/dev/null || die "could not create the Gateway"
kubectl -n wren wait --for=condition=Programmed gateway/wren-edge --timeout="$(budget 150)s" >/dev/null \
  || gateway_api_die "Gateway wren-edge was not programmed"
k apply -f manifests/40-phoenix-archive-route.yaml >/dev/null || die "could not create the HTTPRoute"
# Annotations do not move a custom resource's generation, so both stay at 1
# and check.sh can tell an edited spec from this mark.
k -n wren annotate gateway wren-edge "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the Gateway"
k -n "$NS" annotate httproute phoenix-archive "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the HTTPRoute"
for d in phoenix-archive phoenix-vault; do
  kubectl -n ledger-db rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done
kubectl -n "$NS" rollout status deploy/phoenix-web --timeout="$(budget 120)s" >/dev/null || die "phoenix-web did not roll out"
mark "Gateway programmed, route applied"

resolved=""
for _ in $(seq 1 30); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  resolved=$(k -n "$NS" get httproute phoenix-archive -o jsonpath='{.status.parents[*].conditions[?(@.type=="ResolvedRefs")].status}' 2>/dev/null || true)
  if [ "$resolved" = "False" ]; then break; fi
  sleep 3
done
[ "$resolved" = "False" ] || gateway_api_die "the route's references were never reported as unresolved (ResolvedRefs: ${resolved:-no status})"
wait_log phoenix-web 'edge=fail\(http [45][0-9][0-9]' 30 || die "phoenix-web never got the error"
mark "the route may not use its backend; phoenix-web gets an error"

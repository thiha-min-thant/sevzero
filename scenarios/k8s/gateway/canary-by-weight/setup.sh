#!/usr/bin/env bash
# Prepares the starting state for k8s/gateway/canary-by-weight: a Gateway and
# a route that send everything to the stable Service, a canary with its own
# Service that gets nothing, and two callers. Nothing is broken; the trainee
# rewrites the route's rules. Runs on the host with kubectl only, written for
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

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k apply -f manifests/10-phoenix-api.yaml -f manifests/11-phoenix-api-canary.yaml \
  -f manifests/20-phoenix-web.yaml -f manifests/21-phoenix-qa.yaml >/dev/null || die "could not apply the workloads"
# The nonce on a Deployment lets check.sh tell the deployed object from a
# recreated look-alike; this is its only update, so metadata.generation is 2.
k -n "$NS" annotate deploy phoenix-api phoenix-api-canary phoenix-web phoenix-qa "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"
install_gateway_api "$ADDON"

k apply -f manifests/30-phoenix-edge.yaml >/dev/null || die "could not create the Gateway"
kubectl -n "$NS" wait --for=condition=Programmed gateway/phoenix-edge --timeout="$(budget 150)s" >/dev/null \
  || gateway_api_die "Gateway phoenix-edge was not programmed"
k apply -f manifests/40-phoenix-api-route.yaml >/dev/null || die "could not create the HTTPRoute"
# The Gateway is not to be edited (annotations do not move a custom
# resource's generation, so it stays at 1). The route is the trainee's to
# edit: only its identity is graded.
k -n "$NS" annotate gateway phoenix-edge "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the Gateway"
k -n "$NS" annotate httproute phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the HTTPRoute"
for d in phoenix-api phoenix-api-canary phoenix-web phoenix-qa; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done
wait_log phoenix-web 'edge=ok\(phoenix-api-' 30 || gateway_api_die "phoenix-web is not served through the edge"
wait_log phoenix-qa 'edge=ok\(phoenix-api-' 30 || gateway_api_die "phoenix-qa is not served through the edge"
mark "both callers are answered by the stable pods; the canary gets nothing"

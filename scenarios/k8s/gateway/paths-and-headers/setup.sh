#!/usr/bin/env bash
# Prepares the starting state for k8s/gateway/paths-and-headers: two
# backends, a Gateway API controller, a programmed Gateway without routes and
# phoenix-web calling it. Nothing is broken; the trainee writes the
# HTTPRoute. Runs on the host with kubectl only, written for bash 3.2.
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
k apply -f manifests/10-phoenix-api.yaml -f manifests/15-phoenix-archive.yaml -f manifests/20-phoenix-web.yaml >/dev/null \
  || die "could not apply the workloads"
# The nonce on a Deployment lets check.sh tell the deployed object from a
# recreated look-alike; this is its only update, so metadata.generation is 2.
k -n "$NS" annotate deploy phoenix-api phoenix-archive phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"
install_gateway_api "$ADDON"
k apply -f manifests/30-gateway.yaml >/dev/null || die "could not create the Gateway"
# The Gateway is not to be touched either: nonce, and generation 1
# (annotations do not move a custom resource's generation).
k -n "$NS" annotate gateway phoenix-edge "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the Gateway"
for d in phoenix-api phoenix-archive phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done
kubectl -n "$NS" wait --for=condition=Programmed gateway/phoenix-edge --timeout="$(budget 120)s" >/dev/null \
  || die "the controller did not program Gateway phoenix-edge"
# A Gateway without routes answers 404 to everything.
wait_log phoenix-web 'api=404 header=404 archive=404 post=404 other=404' 40 || die "phoenix-web does not get 404 from the edge: $(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)"
mark "the edge is up and routes nothing"

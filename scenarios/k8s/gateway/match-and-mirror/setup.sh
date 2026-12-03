#!/usr/bin/env bash
# Prepares the starting state for k8s/gateway/match-and-mirror: phoenix-api
# behind a Gateway and one HTTPRoute that sends every request to it, two
# waiting Services (phoenix-beta and phoenix-shadow), and phoenix-web probing
# five request shapes. Nothing is broken; the trainee adds header and query
# matches and mirrors default traffic. Runs on the host with kubectl only,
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
k apply -f manifests/10-phoenix-api.yaml -f manifests/11-phoenix-beta.yaml \
  -f manifests/12-phoenix-shadow.yaml -f manifests/20-phoenix-web.yaml >/dev/null \
  || die "could not apply the workloads"
# The nonce on a Deployment lets check.sh tell the deployed object from a
# recreated look-alike; this is its only update, so metadata.generation is 2.
k -n "$NS" annotate deploy phoenix-api phoenix-beta phoenix-shadow phoenix-web \
  "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"
install_gateway_api "$ADDON"
k apply -f manifests/30-gateway.yaml >/dev/null || die "could not create the Gateway and its route"
# The Gateway is not to be touched: nonce, and generation 1 (annotations do
# not move a custom resource's generation). The route is the trainee's to
# edit, so only its identity is graded.
k -n "$NS" annotate gateway phoenix-edge "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the Gateway"
k -n "$NS" annotate httproute phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the HTTPRoute"
for d in phoenix-api phoenix-beta phoenix-shadow phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done
kubectl -n "$NS" wait --for=condition=Programmed gateway/phoenix-edge --timeout="$(budget 120)s" >/dev/null \
  || die "the controller did not program Gateway phoenix-edge"

# Today: every probe goes to phoenix-api and nothing reaches phoenix-shadow.
wait_log phoenix-web 'base=ok\(phoenix-api-[a-z0-9-]+\) hdr=ok\(phoenix-api-[a-z0-9-]+\) hdr_other=ok\(phoenix-api-[a-z0-9-]+\) qry=ok\(phoenix-api-[a-z0-9-]+\) qry_other=ok\(phoenix-api-[a-z0-9-]+\)$' 40 \
  || die "phoenix-web does not see the edge as it should be at the start: $(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)"
hits=$(k -n "$NS" logs deploy/phoenix-shadow 2>/dev/null | grep -c 'GET /hostname$' || true)
[ "${hits:-0}" -eq 0 ] || die "phoenix-shadow already received $hits /hostname request(s) before mirroring was configured"
mark "all five probes reach phoenix-api; phoenix-beta and phoenix-shadow receive no traffic"

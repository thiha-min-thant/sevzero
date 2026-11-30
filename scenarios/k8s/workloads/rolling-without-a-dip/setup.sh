#!/usr/bin/env bash
# Prepares the starting state for k8s/workloads/rolling-without-a-dip: four
# phoenix-api pods under a Recreate strategy and a caller that logs every
# call. Nothing is broken until the next update; the trainee changes the
# strategy and makes one. Runs on the host with kubectl only, written for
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
    if k -n "$NS" logs "deploy/$deploy" --tail=2 2>/dev/null | grep -Eq "$pattern"; then return 0; fi
    sleep 3
    i=$(( i + 1 ))
  done
  return 1
}

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
# phoenix-api first, and ready, before its caller exists: check.sh counts
# every failed call in the caller's recent log, so there must be none from
# the minute the cluster came up.
k apply -f manifests/10-phoenix-api.yaml >/dev/null || die "could not apply phoenix-api"
kubectl -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget 150)s" >/dev/null || die "phoenix-api did not roll out"
k apply -f manifests/20-phoenix-web.yaml >/dev/null || die "could not apply phoenix-web"
# phoenix-web is not to be touched: nonce and generation 2. phoenix-api is
# the trainee's to edit, so only its identity is graded.
k -n "$NS" annotate deploy phoenix-api phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"
kubectl -n "$NS" rollout status deploy/phoenix-web --timeout="$(budget 120)s" >/dev/null || die "phoenix-web did not roll out"
wait_log phoenix-web 'ok: answered by phoenix-api-' 30 || die "phoenix-web never got an answer"
if k -n "$NS" logs deploy/phoenix-web 2>/dev/null | grep -q 'unreachable'; then
  die "phoenix-web logged a failed call before the scenario started"
fi
mark "four pods answer; the strategy is Recreate"

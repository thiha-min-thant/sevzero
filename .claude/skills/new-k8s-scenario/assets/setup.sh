#!/usr/bin/env bash
# Plants the incident for __ID__: applies the manifests and waits for the
# SYMPTOM (not for the objects) before returning. Runs on the host with
# kubectl only, written for bash 3.2. One wall-clock deadline keeps the whole
# script, including the failure diagnostic, inside sev's 5-minute kill, after
# which sev discards everything the script printed.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=__NS__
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

k apply -f manifests/ >/dev/null || die "could not apply the manifests"
# The nonce on the Deployment lets check.sh tell the deployed object from a
# recreated look-alike; this is its only update, so metadata.generation is 2.
k -n "$NS" annotate deploy __APP__ "__NS__.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployment"
kubectl -n "$NS" rollout status deploy/__APP__ --timeout="$(budget 120)s" >/dev/null || die "__APP__ did not roll out"
mark "manifests applied"

# TODO: break it here if the manifests alone do not (apply the chaos object,
#       patch the thing, scale the thing).

# Wait for the symptom, bounded by the loop and by the deadline.
for _ in $(seq 1 40); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if k -n "$NS" logs deploy/__APP__-client --tail=3 2>/dev/null | grep 'unreachable' >/dev/null; then
    mark "the client reports the failure"
    exit 0
  fi
  sleep 3
done
die "the client never reported the failure"

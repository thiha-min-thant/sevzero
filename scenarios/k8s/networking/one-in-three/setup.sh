#!/usr/bin/env bash
# Plants the incident for k8s/networking/one-in-three: the phoenix-api
# Service selects on app=phoenix-api, and the canary Deployment, which
# listens on another port, carries that label too. Waits for the SYMPTOM:
# phoenix-web logs both answered and refused calls. Runs on the host with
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

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k apply -f manifests/10-phoenix-api.yaml -f manifests/15-phoenix-api-canary.yaml -f manifests/20-phoenix-web.yaml >/dev/null \
  || die "could not apply the workloads"
# The nonce on a Deployment lets check.sh tell the deployed object from a
# recreated look-alike; this is its only update, so metadata.generation is 2.
k -n "$NS" annotate deploy phoenix-api phoenix-api-canary phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"
for d in phoenix-api phoenix-api-canary phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done
mark "workloads up"

# Both outcomes have to show up: an answered call (the stable pods work) and
# a refused one (the canary is in the pool).
seen_ok=0
seen_refused=0
for _ in $(seq 1 50); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  log=$(k -n "$NS" logs deploy/phoenix-web --tail=40 2>/dev/null || true)
  case "$log" in *'ok: phoenix-api answered'*) seen_ok=1 ;; esac
  case "$log" in *'phoenix-api unreachable (curl exit 7)'*) seen_refused=1 ;; esac
  if [ "$seen_ok" -eq 1 ] && [ "$seen_refused" -eq 1 ]; then
    mark "phoenix-web sees answered and refused calls"
    exit 0
  fi
  sleep 3
done
die "phoenix-web never showed the mix of answered and refused calls (answered: $seen_ok, refused: $seen_refused)"

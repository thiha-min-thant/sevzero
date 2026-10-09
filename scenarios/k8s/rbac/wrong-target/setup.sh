#!/usr/bin/env bash
# Builds the broken state for k8s/rbac/wrong-target: deploys phoenix-api,
# phoenix-web and the SRE team's canary, stamps the ledger Deployments with the
# session nonce, then starts the game day's chaoskube exactly as its author
# wrote it (a label selector, no namespace limit, a cluster-wide binding) and
# waits until it has really deleted a phoenix-api pod. The symptom is that
# kill, not the running tool: setup exits 1 with a diagnostic if no phoenix-api
# pod went down inside the budget.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

# One wall-clock deadline for the whole script, 30 s inside sev's 5-minute cap,
# so that a slow image pull can never push a later wait past the point where
# sev would kill us without a diagnostic. Every wait gets min(its own cap,
# what is left), never less than 1 s.
DEADLINE=$(( $(date +%s) + 270 ))
budget() {
  local want=$1 left
  left=$(( DEADLINE - $(date +%s) ))
  if [ "$left" -lt 1 ]; then
    left=1
  fi
  if [ "$left" -lt "$want" ]; then
    echo "$left"
  else
    echo "$want"
  fi
}
# Plain API calls are bounded by --request-timeout; rollout status gets --timeout.
k() { kubectl --request-timeout=30s "$@"; }

die() {
  echo "setup: $*" >&2
  echo "--- ledger" >&2
  k -n ledger get deploy,pods >&2 || true
  echo "--- gameday" >&2
  k -n gameday get deploy,pods >&2 || true
  k -n gameday describe deploy chaoskube 2>/dev/null | tail -n 25 >&2 || true
  k -n gameday logs deploy/chaoskube --tail=20 >&2 || true
  exit 1
}

# Sorted UIDs of the phoenix-api pods that are not already terminating, on one
# line; empty when there are none.
snapshot() {
  k -n ledger get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.metadata.uid}{" "}{.metadata.deletionTimestamp}{"\n"}{end}' 2>/dev/null \
    | awk 'NF == 1 { print $1 }' | sort | tr '\n' ' '
}

# 1. Namespaces, the application and the canary. The session nonce goes on the
#    ledger Deployments so that check can tell them from recreated look-alikes.
echo "setup: deploying phoenix-api, phoenix-web and the game-day canary"
k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create the namespaces"
k apply -f manifests/10-phoenix-api.yaml -f manifests/20-phoenix-web.yaml -f manifests/30-canary.yaml >/dev/null \
  || die "could not apply the application manifests"
k -n ledger annotate deploy phoenix-api phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the ledger Deployments"
kubectl -n ledger rollout status deploy/phoenix-api --timeout="$(budget 120)s" >/dev/null \
  || die "phoenix-api did not roll out"
kubectl -n ledger rollout status deploy/phoenix-web --timeout="$(budget 60)s" >/dev/null \
  || die "phoenix-web did not roll out"
kubectl -n gameday rollout status deploy/canary --timeout="$(budget 60)s" >/dev/null \
  || die "the canary did not roll out"

# 2. The game day's pod killer, as its author configured it. Only now, so the
#    rollouts above were not disturbed by it.
echo "setup: starting the game day's chaoskube"
before=$(snapshot || true)
[ -n "$before" ] || die "no phoenix-api pods found before starting chaoskube"
k apply -f manifests/40-chaoskube.yaml >/dev/null || die "could not apply the chaoskube manifests"
kubectl -n gameday rollout status deploy/chaoskube --timeout="$(budget 90)s" >/dev/null \
  || die "chaoskube did not roll out"

# 3. Wait for the symptom. chaoskube picks one victim at start and then every
#    10 s, from one random pod per owner: a phoenix-api pod loses the coin toss
#    with probability 1/2 per tick, so a ledger kill is near certain within a
#    minute (1 in 64 to miss) and all but certain within the loop's ~150 s
#    (60 polls of 2 s plus two short API calls each). Done when its log names
#    a ledger victim and the phoenix-api pod set has changed; bounded by the
#    loop and by the script deadline.
victim=""
for _ in $(seq 1 60); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    break
  fi
  victim=$(k -n gameday logs deploy/chaoskube --tail=200 2>/dev/null \
    | grep 'terminating pod' | grep -E ' namespace=ledger( |$)' | head -n 1 || true)
  if [ -n "$victim" ]; then
    after=$(snapshot || true)
    if [ -n "$after" ] && [ "$after" != "$before" ]; then
      break
    fi
    victim=""
  fi
  sleep 2
done
[ -n "$victim" ] || die "chaoskube never deleted a phoenix-api pod (pods before: $before)"

echo "setup: chaoskube is deleting phoenix-api pods: $victim"

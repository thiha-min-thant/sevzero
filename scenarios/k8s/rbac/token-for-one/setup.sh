#!/usr/bin/env bash
# Injects the fault for k8s/rbac/token-for-one: the ServiceAccount that two
# workloads share hands out no token any more (automountServiceAccountToken:
# false), which is right for one of them and breaks the other, which calls
# the API. Runs on the host with kubectl only, written for bash 3.2.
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

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k apply -f manifests/05-account.yaml >/dev/null || die "could not create the account and its rights"
k apply -f manifests/10-phoenix-reporter.yaml -f manifests/20-phoenix-web.yaml >/dev/null || die "could not apply the workloads"
# The nonce tells check.sh that an object is the one that was deployed and
# not a look-alike. phoenix-web is not to be touched: this annotation is its
# only update, so its generation stays 2. phoenix-reporter is the trainee's
# to edit, so only its identity is graded.
k -n "$NS" annotate deploy phoenix-reporter phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"
k -n "$NS" annotate serviceaccount phoenix "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the ServiceAccount"
for d in phoenix-reporter phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 150)s" >/dev/null || die "$d did not roll out"
done

# The symptom: the reporter has no token and says so; phoenix-web has none
# either, which is as it should be.
wait_log phoenix-reporter 'list pods in ledger: no API token mounted' 30 || die "phoenix-reporter does not miss its token"
wait_log phoenix-web 'api token absent' 30 || die "phoenix-web has a token mounted"
mark "the account hands out no token: the reporter cannot call the API, and phoenix-web has none to lose"

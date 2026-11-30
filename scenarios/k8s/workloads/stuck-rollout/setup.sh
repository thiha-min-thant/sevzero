#!/usr/bin/env bash
# Plants the incident for k8s/workloads/stuck-rollout: phoenix-api runs three
# replicas, then a release to an image tag that does not exist. Waits for the
# SYMPTOM: a pod of the new ReplicaSet that cannot pull its image while the
# old pods keep serving. Runs on the host with kubectl only, written for bash
# 3.2.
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

BAD=registry.k8s.io/e2e-test-images/agnhost:2.57-ledger.3   # the release: no such tag

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k apply -f manifests/10-phoenix-api.yaml -f manifests/20-phoenix-web.yaml >/dev/null || die "could not apply the workloads"
for d in phoenix-api phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 150)s" >/dev/null || die "$d did not roll out"
done
wait_log phoenix-web 'ok: phoenix-api answered' 30 || die "phoenix-web never got an answer from phoenix-api"

# The nonce tells check.sh the Deployment is the deployed one; the name of
# the ReplicaSet that runs now is the pod template to come back to (a
# ReplicaSet's name is derived from its template, so the same name later
# means the same template).
first=$(k -n "$NS" get rs -l app=phoenix-api -o jsonpath='{.items[0].metadata.name}') || die "could not read the ReplicaSet"
[ -n "$first" ] || die "phoenix-api has no ReplicaSet"
k -n "$NS" annotate deploy phoenix-api "ledger.internal/instance=$SEV_NONCE" "ledger.internal/before-release=$first" --overwrite >/dev/null \
  || die "could not tag phoenix-api"
k -n "$NS" annotate deploy phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag phoenix-web"
# kubectl rollout undo replaces the Deployment's annotations with those of the
# ReplicaSet it returns to. The Deployment controller copies ours onto the
# current ReplicaSet; the release must not start before that has happened, or
# an honest undo would wipe the marks check.sh looks for.
copied=""
for _ in $(seq 1 20); do
  copied=$(k -n "$NS" get rs "$first" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null || true)
  if [ "$copied" = "$SEV_NONCE" ]; then break; fi
  sleep 2
done
[ "$copied" = "$SEV_NONCE" ] || die "the ReplicaSet never received the Deployment's annotations"
mark "phoenix-api serving from $first"

k -n "$NS" set image deploy/phoenix-api "server=$BAD" >/dev/null || die "could not start the release"
for _ in $(seq 1 40); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  reasons=$(k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{.items[*].status.containerStatuses[*].state.waiting.reason}' 2>/dev/null || true)
  case "$reasons" in
    *ErrImagePull*|*ImagePullBackOff*)
      mark "the release is stuck on an image that cannot be pulled"
      exit 0 ;;
  esac
  sleep 3
done
die "the release never got stuck (waiting reasons: ${reasons:-none})"

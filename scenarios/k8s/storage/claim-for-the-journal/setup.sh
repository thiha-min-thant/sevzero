#!/usr/bin/env bash
# Prepares the starting state for k8s/storage/claim-for-the-journal:
# phoenix-archive appending to a journal on an emptyDir. Nothing is broken;
# the trainee gives it a PersistentVolumeClaim. Runs on the host with kubectl
# only, written for bash 3.2.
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
k apply -f manifests/10-phoenix-archive.yaml >/dev/null || die "could not apply phoenix-archive"
# The nonce tells check.sh that the Deployment is the deployed object and not
# a recreated one. It is the trainee's to edit, so only identity is graded.
k -n "$NS" annotate deploy phoenix-archive "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag phoenix-archive"
kubectl -n "$NS" rollout status deploy/phoenix-archive --timeout="$(budget 150)s" >/dev/null || die "phoenix-archive did not roll out"
wait_log phoenix-archive 'the journal has 0 lines from before this start' 30 || die "phoenix-archive never reported its journal"
k get storageclass standard >/dev/null 2>&1 || die "the cluster has no StorageClass named standard"
mark "phoenix-archive writes its journal to an emptyDir"

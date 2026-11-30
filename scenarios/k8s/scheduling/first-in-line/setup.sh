#!/usr/bin/env bash
# Prepares the starting state for k8s/scheduling/first-in-line: a node that
# offers two report slots, batch work that holds both, and an API Pod that
# is Pending for want of one. Nothing is broken; the trainee creates a
# PriorityClass and uses it. Runs on the host with kubectl only, written
# for bash 3.2.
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

SLOT='ledger\.internal/slot'

# The slots are an extended resource that the node advertises in its status,
# so that the scenario does not depend on how many CPUs the host has. The
# kubelet takes a capacity it does not manage over into what the scheduler
# may allocate.
NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}') || die "could not read the node's name"
[ -n "$NODE" ] || die "the cluster has no node"
k patch node "$NODE" --subresource=status --type=merge -p '{"status":{"capacity":{"ledger.internal/slot":"2"}}}' >/dev/null \
  || die "could not advertise the report slots in the node's status (kubectl patch --subresource needs kubectl 1.24 or newer)"
slots=""
for _ in $(seq 1 40); do
  slots=$(k get node "$NODE" -o jsonpath="{.status.allocatable.$SLOT}" 2>/dev/null || true)
  if [ "$slots" = "2" ]; then break; fi
  sleep 3
done
[ "$slots" = "2" ] || die "the node does not offer two report slots to the scheduler (allocatable: ${slots:-none})"
mark "the node offers two report slots"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
# Batch first, so that it holds both slots before the API asks for one.
k apply -f manifests/10-phoenix-batch.yaml >/dev/null || die "could not apply phoenix-batch"
kubectl -n "$NS" rollout status deploy/phoenix-batch --timeout="$(budget 150)s" >/dev/null || die "phoenix-batch did not roll out"
k apply -f manifests/20-phoenix-api.yaml >/dev/null || die "could not apply phoenix-api"
# The nonce tells check.sh that a Deployment is the deployed object and not
# a look-alike. phoenix-batch is not to be touched: the annotation is its
# only update, so its generation stays 2. phoenix-api is the trainee's to
# edit, so only its identity is graded.
k -n "$NS" annotate deploy phoenix-batch phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"

# The symptom: the scheduler finds no slot for the API's Pod.
reason=""
for _ in $(seq 1 30); do
  reason=$(k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{.items[*].status.conditions[?(@.type=="PodScheduled")].reason}' 2>/dev/null || true)
  if [ "$reason" = "Unschedulable" ]; then break; fi
  sleep 3
done
[ "$reason" = "Unschedulable" ] || die "phoenix-api's Pod is not Pending for want of a slot (PodScheduled reason: ${reason:-none})"
classes=$(k get priorityclasses -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}') || die "could not list the PriorityClasses"
case " $classes " in
  *" ledger-critical "*) die "a PriorityClass ledger-critical exists already" ;;
esac
mark "phoenix-batch holds both slots; phoenix-api's Pod is Pending"

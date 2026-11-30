#!/usr/bin/env bash
# Prepares the starting state for k8s/scheduling/drain-for-maintenance: three
# nodes, phoenix-api spread over the two workers under a disruption budget, a
# pod with an emptyDir on the second worker, and a caller on the control
# plane that logs every call. Nothing is broken; the trainee drains the
# second worker. Runs on the host with kubectl only, written for bash 3.2.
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
# sha256_of TEXT: the hex digest, with whichever tool the host has.
sha256_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | sha256sum)
  else
    digest=$(printf '%s' "$1" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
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

# kind waits for the control plane only; the workers join a little later.
kubectl wait --for=condition=Ready nodes --all --timeout="$(budget 180)s" >/dev/null || die "not every node became Ready: $(k get nodes 2>&1 || true)"
WORKERS=$(k get nodes -l '!node-role.kubernetes.io/control-plane' --sort-by=.metadata.name -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}') \
  || die "could not list the worker nodes"
[ "$(printf '%s\n' "$WORKERS" | grep -c .)" = "2" ] || die "expected two worker nodes, found: $WORKERS"
WORKER1=$(printf '%s\n' "$WORKERS" | sed -n '1p')
WORKER2=$(printf '%s\n' "$WORKERS" | sed -n '2p')

# wren-cache prefers the node with this label; it is how the pod with the
# emptyDir gets onto the node that will be drained.
k label node "$WORKER2" ledger.internal/cache=preferred --overwrite >/dev/null || die "could not label $WORKER2"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
# phoenix-api first, and ready, before its caller exists: check.sh reads the
# caller's whole log as the record of the maintenance.
k apply -f manifests/10-phoenix-api.yaml -f manifests/30-wren-cache.yaml >/dev/null || die "could not apply the workloads"
for d in phoenix-api wren-cache; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 150)s" >/dev/null || die "$d did not roll out"
done
k apply -f manifests/20-phoenix-web.yaml >/dev/null || die "could not apply phoenix-web"
# None of them is to be touched: nonce and generation 2 on the Deployments,
# nonce and generation 1 on the budget (annotations do not move it).
k -n "$NS" annotate deploy phoenix-api phoenix-web wren-cache "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"
k -n "$NS" annotate pdb phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the budget"
kubectl -n "$NS" rollout status deploy/phoenix-web --timeout="$(budget 120)s" >/dev/null || die "phoenix-web did not roll out"
wait_log phoenix-web 'ok: answered by phoenix-api-' 30 || die "phoenix-web never got an answer"

# The task needs something to move: at least one phoenix-api pod and the
# cache on the second worker.
there=$(k -n "$NS" get pods -o jsonpath='{range .items[*]}{.spec.nodeName}{"|"}{.metadata.labels.app}{"\n"}{end}' | grep "^$WORKER2|" || true)
printf '%s\n' "$there" | grep -x "$WORKER2|phoenix-api" >/dev/null || die "no phoenix-api pod landed on $WORKER2: $(k -n "$NS" get pods -o wide 2>&1 || true)"
printf '%s\n' "$there" | grep -x "$WORKER2|wren-cache" >/dev/null || die "wren-cache did not land on $WORKER2: $(k -n "$NS" get pods -o wide 2>&1 || true)"

# The caller's log is the record check.sh reads. The pod is quiet until its
# first answer, so a failed call in its log now is a real one; and the log
# has to stay this pod's, so a hash of its UID with the nonce goes on the
# namespace, with a hash of the name of the node to drain.
caller=$(k -n "$NS" get pods -l app=phoenix-web -o jsonpath='{range .items[*]}{.metadata.uid}{"|"}{.metadata.name}{"\n"}{end}') \
  || die "could not list phoenix-web's pods"
[ "$(printf '%s\n' "$caller" | grep -c .)" = "1" ] || die "expected one phoenix-web pod, found: $caller"
early=$(k -n "$NS" logs "${caller##*|}" 2>/dev/null | grep 'unreachable' || true)
[ -z "$early" ] || die "phoenix-web logged a failed call before the scenario started: $early"
k annotate namespace "$NS" "ledger.internal/instance=$SEV_NONCE" "ledger.internal/caller=$(sha256_of "$SEV_NONCE:${caller%%|*}")" \
  "ledger.internal/maintenance=$(sha256_of "$SEV_NONCE:$WORKER2")" --overwrite >/dev/null || die "could not record the caller and the node"
mark "phoenix-api runs on $WORKER1 and $WORKER2; $WORKER2 is the node to take out of service"

#!/usr/bin/env bash
# Prepares the starting state for k8s/scheduling/two-and-two: two workers in
# two zones and four replicas that all stand in the first. Nothing is
# broken; the trainee adds a topology spread constraint and rolls the
# Deployment. Runs on the host with kubectl only, written for bash 3.2.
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

# kind waits for the control plane only; the workers join a little later.
kubectl wait --for=condition=Ready nodes --all --timeout="$(budget 180)s" >/dev/null || die "not every node became Ready: $(k get nodes 2>&1 || true)"
WORKERS=$(k get nodes -l '!node-role.kubernetes.io/control-plane' --sort-by=.metadata.name -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}') \
  || die "could not list the worker nodes"
[ "$(printf '%s\n' "$WORKERS" | grep -c .)" = "2" ] || die "expected two worker nodes, found: $WORKERS"
WORKER1=$(printf '%s\n' "$WORKERS" | sed -n '1p')
WORKER2=$(printf '%s\n' "$WORKERS" | sed -n '2p')
# zones_of_workers: "name=zone" for every worker, sorted by name, on one line.
zones_of_workers() {
  k get nodes -l '!node-role.kubernetes.io/control-plane' --sort-by=.metadata.name \
    -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.labels.topology\.kubernetes\.io/zone}{" "}{end}' 2>/dev/null
}

k label node "$WORKER1" topology.kubernetes.io/zone=zone-a --overwrite >/dev/null || die "could not label $WORKER1"
k label node "$WORKER2" topology.kubernetes.io/zone=zone-b --overwrite >/dev/null || die "could not label $WORKER2"

# All four replicas in zone-a, as after a maintenance of the other zone: the
# second worker is closed to new Pods while they are placed, then opened.
k cordon "$WORKER2" >/dev/null || die "could not cordon $WORKER2"
k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k apply -f manifests/10-phoenix-api.yaml -f manifests/20-phoenix-api-service.yaml >/dev/null || die "could not apply phoenix-api"
kubectl -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget 150)s" >/dev/null || die "phoenix-api did not roll out"
k uncordon "$WORKER2" >/dev/null || die "could not uncordon $WORKER2"
# The Deployment is the trainee's to edit, so only its identity is graded.
# What the workers' zones were goes on the namespace as a hash with the
# nonce.
k -n "$NS" annotate deploy phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the Deployment"
zones=$(zones_of_workers) || die "could not read the workers' zones"
[ "$zones" = "$WORKER1=zone-a $WORKER2=zone-b " ] || die "the workers' zones are not as set: $zones"
k annotate namespace "$NS" "ledger.internal/instance=$SEV_NONCE" "ledger.internal/zones=$(sha256_of "$SEV_NONCE:$zones")" --overwrite >/dev/null \
  || die "could not record the zones"
there=$(k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort | uniq -c | tr -s ' ' | tr '\n' ';')
[ "$there" = " 4 $WORKER1;" ] || die "the four replicas are not all on $WORKER1: $there"
mark "four replicas of phoenix-api in zone-a, none in zone-b"

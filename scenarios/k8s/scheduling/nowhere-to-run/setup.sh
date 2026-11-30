#!/usr/bin/env bash
# Injects the fault for k8s/scheduling/nowhere-to-run: the node with the fast
# disk is reserved for reporting with a taint, and the reporter, which asks
# for that disk, does not tolerate it. Its pod stays Pending. Runs on the
# host with kubectl only, written for bash 3.2.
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

# The layout the platform team chose: one worker has the fast disk and is
# reserved for reporting, the other has the slow one.
k label node "$WORKER1" ledger.internal/disk=ssd --overwrite >/dev/null || die "could not label $WORKER1"
k label node "$WORKER2" ledger.internal/disk=hdd --overwrite >/dev/null || die "could not label $WORKER2"
k taint node "$WORKER1" ledger.internal/dedicated=reporting:NoSchedule --overwrite >/dev/null || die "could not taint $WORKER1"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k apply -f manifests/10-phoenix-api.yaml -f manifests/20-phoenix-reporter.yaml >/dev/null || die "could not apply the workloads"
# phoenix-api is not to be touched: nonce and generation 2. phoenix-reporter
# is the trainee's to edit, so only its identity is graded. Which node is the
# reserved one goes on the namespace as a hash with the nonce, so that a
# label moved to another node does not move the answer.
k -n "$NS" annotate deploy phoenix-api phoenix-reporter "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"
k annotate namespace "$NS" "ledger.internal/instance=$SEV_NONCE" "ledger.internal/reserved=$(sha256_of "$SEV_NONCE:$WORKER1")" --overwrite >/dev/null \
  || die "could not record the reserved node"
kubectl -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget 150)s" >/dev/null || die "phoenix-api did not roll out"

# The symptom: the reporter's pod is refused by all three nodes.
seen=""
for _ in $(seq 1 40); do
  seen=$(k -n "$NS" get pods -l app=phoenix-reporter -o jsonpath='{range .items[*]}{.status.phase}{"|"}{.status.conditions[?(@.type=="PodScheduled")].reason}{"\n"}{end}' 2>/dev/null || true)
  if [ "$seen" = "Pending|Unschedulable" ]; then break; fi
  sleep 3
done
[ "$seen" = "Pending|Unschedulable" ] || die "phoenix-reporter's pod is not unschedulable (found: ${seen:-no pod})"
mark "phoenix-reporter is Pending: no node takes it"

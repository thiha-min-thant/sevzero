#!/usr/bin/env bash
# Prepares the starting state for k8s/scheduling/fast-disks-only: two workers
# with fast disks, one of them marked as in quarantine with a label, and
# three replicas that all run on the quarantined one. Nothing is broken; the
# trainee writes the node affinity. Runs on the host with kubectl only,
# written for bash 3.2.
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
# layout_of_workers: "name=disk/quarantine" for every worker, sorted by name,
# on one line.
layout_of_workers() {
  k get nodes -l '!node-role.kubernetes.io/control-plane' --sort-by=.metadata.name \
    -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.labels.ledger\.internal/disk}/{.metadata.labels.ledger\.internal/quarantine}{" "}{end}' 2>/dev/null
}

# kind waits for the control plane only; the workers join a little later.
kubectl wait --for=condition=Ready nodes --all --timeout="$(budget 180)s" >/dev/null || die "not every node became Ready: $(k get nodes 2>&1 || true)"
WORKERS=$(k get nodes -l '!node-role.kubernetes.io/control-plane' --sort-by=.metadata.name -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}') \
  || die "could not list the worker nodes"
[ "$(printf '%s\n' "$WORKERS" | grep -c .)" = "2" ] || die "expected two worker nodes, found: $WORKERS"
WORKER1=$(printf '%s\n' "$WORKERS" | sed -n '1p')
WORKER2=$(printf '%s\n' "$WORKERS" | sed -n '2p')

# The layout: both workers have the fast disk; the second is in quarantine,
# which the hardware team says with a label and not with a taint.
k label node "$WORKER1" ledger.internal/disk=ssd --overwrite >/dev/null || die "could not label $WORKER1"
k label node "$WORKER2" ledger.internal/disk=ssd ledger.internal/quarantine=firmware --overwrite >/dev/null || die "could not label $WORKER2"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
# All three replicas onto the quarantined node, as after a drain of the
# other one: that worker is closed while they are placed, and opened again.
k cordon "$WORKER1" >/dev/null || die "could not cordon $WORKER1"
k apply -f manifests/10-phoenix-archive.yaml >/dev/null || die "could not apply phoenix-archive"
# The nonce tells check.sh that the Deployment is the deployed object and not
# a look-alike. It is the trainee's to edit, so only its identity is graded.
k -n "$NS" annotate deploy phoenix-archive "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag phoenix-archive"
kubectl -n "$NS" rollout status deploy/phoenix-archive --timeout="$(budget 150)s" >/dev/null || die "phoenix-archive did not roll out"
k uncordon "$WORKER1" >/dev/null || die "could not uncordon $WORKER1"

# What the workers look like goes on the namespace as a hash with the nonce,
# so that a label that was moved or removed does not move the answer.
layout=$(layout_of_workers) || die "could not read the workers' labels"
[ "$layout" = "$WORKER1=ssd/ $WORKER2=ssd/firmware " ] || die "the workers' labels are not as set: $layout"
k annotate namespace "$NS" "ledger.internal/instance=$SEV_NONCE" "ledger.internal/layout=$(sha256_of "$SEV_NONCE:$layout")" --overwrite >/dev/null \
  || die "could not record the layout"

# The start: every replica on the node in quarantine, and the other worker
# open again.
placed=$(k -n "$NS" get pods -l app=phoenix-archive -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u | tr '\n' ' ') \
  || die "could not see where phoenix-archive runs"
[ "$placed" = "$WORKER2 " ] || die "phoenix-archive's replicas are not all on $WORKER2 (they are on: $placed)"
closed=$(k get node "$WORKER1" -o jsonpath='{.spec.unschedulable}') || die "could not read $WORKER1"
[ "$closed" != "true" ] || die "$WORKER1 is still cordoned"
mark "three replicas of phoenix-archive on $WORKER2, which is in quarantine; $WORKER1 is open"

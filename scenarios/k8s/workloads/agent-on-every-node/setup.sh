#!/usr/bin/env bash
# Prepares the starting state for k8s/workloads/agent-on-every-node: three
# nodes and the Wren agent as a Deployment with one replica. Nothing is
# broken; the trainee replaces it with a DaemonSet. Runs on the host with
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

# kind waits for the control plane only; the workers join a little later.
kubectl wait --for=condition=Ready nodes --all --timeout="$(budget 180)s" >/dev/null || die "not every node became Ready: $(k get nodes 2>&1 || true)"
nodes=$(k get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | grep -c . || true)
[ "$nodes" = "3" ] || die "expected three nodes, found $nodes"
tainted=$(k get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[*].spec.taints[?(@.key=="node-role.kubernetes.io/control-plane")].effect}')
[ "$tainted" = "NoSchedule" ] || die "the control plane does not carry its NoSchedule taint (found: ${tainted:-none})"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k apply -f manifests/10-wren-agent.yaml >/dev/null || die "could not apply wren-agent"
kubectl -n "$NS" rollout status deploy/wren-agent --timeout="$(budget 150)s" >/dev/null || die "wren-agent did not roll out"
found=0
for _ in $(seq 1 20); do
  if k -n "$NS" logs deploy/wren-agent --tail=1 2>/dev/null | grep 'wren-agent: watching ' >/dev/null; then
    found=1
    break
  fi
  sleep 3
done
[ "$found" -eq 1 ] || die "wren-agent is not reporting"
mark "one agent watches one of three nodes"

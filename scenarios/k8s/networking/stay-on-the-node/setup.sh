#!/usr/bin/env bash
# Prepares the starting state for k8s/networking/stay-on-the-node: an agent
# and a collector on each of three nodes, and a Service that spreads every
# collector's calls over all the agents. Nothing is broken; the trainee
# changes the Service's traffic policy. Runs on the host with kubectl only,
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

# kind waits for the control plane only; the workers join a little later.
kubectl wait --for=condition=Ready nodes --all --timeout="$(budget 180)s" >/dev/null || die "not every node became Ready: $(k get nodes 2>&1 || true)"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k apply -f manifests/10-wren-agent.yaml >/dev/null || die "could not apply wren-agent"
kubectl -n "$NS" rollout status ds/wren-agent --timeout="$(budget 150)s" >/dev/null || die "wren-agent did not roll out"
k apply -f manifests/20-phoenix-collector.yaml >/dev/null || die "could not apply phoenix-collector"
# The DaemonSets are not to be touched: nonce and generation 1 (unlike a
# Deployment's, a DaemonSet's generation moves only with its spec). The
# Service is the trainee's to edit, so only its identity is graded.
k -n "$NS" annotate ds wren-agent phoenix-collector "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the DaemonSets"
k -n "$NS" annotate svc wren-agent "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the Service"
kubectl -n "$NS" rollout status ds/phoenix-collector --timeout="$(budget 150)s" >/dev/null || die "phoenix-collector did not roll out"
generations=$(k -n "$NS" get ds wren-agent phoenix-collector -o jsonpath='{range .items[*]}{.metadata.generation}{end}') || die "could not read the DaemonSets"
[ "$generations" = "11" ] || die "the DaemonSets' generations are '$generations' after tagging, not 1 and 1; check.sh relies on that"

# The starting state: some collector has been answered by an agent that is
# not on its node.
seen=0
for _ in $(seq 1 30); do
  for pod in $(k -n "$NS" get pods -l app=phoenix-collector -o jsonpath='{.items[*].metadata.name}'); do
    answers=$(k -n "$NS" logs "$pod" --tail=20 2>/dev/null | grep -c 'ok: answered by wren-agent-' || true)
    distinct=$(k -n "$NS" logs "$pod" --tail=20 2>/dev/null | grep 'ok: answered by wren-agent-' | sed 's/.*answered by //' | sort -u | grep -c . || true)
    if [ "$answers" -ge 6 ] && [ "$distinct" -ge 2 ]; then seen=1; fi
  done
  if [ "$seen" -eq 1 ]; then break; fi
  sleep 3
done
[ "$seen" -eq 1 ] || die "no collector has been answered by more than one agent"
mark "three agents and three collectors; every collector is answered by all the agents"

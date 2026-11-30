#!/usr/bin/env bash
# Grades k8s/workloads/agent-on-every-node. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - scaling the Deployment to three (not one per node, and it still exists)
#   - a DaemonSet without a toleration (no agent on the control plane)
#   - removing the control plane's taint to get there
#   - a DaemonSet with another container: a hard-coded node name, another
#     image or command, the security settings dropped
#   - three bare pods pinned to the nodes
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
NS=ledger
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR" || exit 2
# from_manifest FILE JSONPATH: a field of an object as its manifest has it,
# read with a client-side dry run (nothing is created).
from_manifest() {
  kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null
}

T='{.spec.template.spec'

# 1. The control plane keeps its taint: the agent has to tolerate it. (The
#    node controller adds taints of its own to a node in trouble, so only
#    this one is looked at.)
nodes=$(k get nodes --sort-by=.metadata.name -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
tainted=$(k get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[*].spec.taints[?(@.key=="node-role.kubernetes.io/control-plane")].effect}' 2>/dev/null)
if [ "$tainted" != "NoSchedule" ]; then
  say_fail "the control plane no longer carries its taint node-role.kubernetes.io/control-plane:NoSchedule; the agent has to tolerate the taint, the node keeps it"
fi

# 2. The Deployment is gone and a DaemonSet has its name and its template.
if k -n "$NS" get deploy wren-agent >/dev/null 2>&1; then
  say_fail "Deployment wren-agent still exists in $NS; the DaemonSet replaces it"
fi
line=$(k -n "$NS" get ds wren-agent -o jsonpath='{.spec.selector.matchLabels.app}{"|"}{.spec.template.metadata.labels.app}{"|"}{.status.desiredNumberScheduled}{"|"}{.status.numberReady}{"|"}{.status.updatedNumberScheduled}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no DaemonSet wren-agent in $NS"
else
  IFS='|' read -r selects labelled desired ready updated <<EOT
$line
EOT
  if [ "$selects" != "wren-agent" ] || [ "$labelled" != "wren-agent" ]; then
    say_fail "the DaemonSet's selector and pod labels must be app=wren-agent, as the Deployment's were"
  fi
  fields="$T"'.containers[*].name}{"|"}'"$T"'.containers[*].image}{"|"}'"$T"'.containers[0].command}{"|"}'"$T"'.containers[0].env[?(@.name=="NODE_NAME")].valueFrom.fieldRef.fieldPath}{"|"}'"$T"'.containers[0].securityContext}{"|"}'"$T"'.securityContext}'
  reference=$(from_manifest manifests/10-wren-agent.yaml "$fields")
  if [ -z "$reference" ]; then
    echo "check: could not read wren-agent's pod template from the manifest" >&2
    exit 2
  fi
  live=$(k -n "$NS" get ds wren-agent -o jsonpath="$fields" 2>/dev/null)
  if [ "$live" != "$reference" ]; then
    say_fail "the DaemonSet's pod template differs from the Deployment's in its container (name, image, command), in NODE_NAME (it comes from the pod's spec.nodeName) or in the security settings; only the kind of workload changes"
  fi

  # 3. It behaves: one ready agent on every node, each watching its own.
  want=$(printf '%s\n' "$nodes" | grep -c .)
  if [ "${desired:-0}" != "$want" ] || [ "${ready:-0}" != "$want" ] || [ "${updated:-0}" != "$want" ]; then
    say_fail "the DaemonSet has ${ready:-0} ready pods for ${desired:-0} nodes it may use, of $want in the cluster; a node whose taint the pods do not tolerate gets none (kubectl -n $NS get ds wren-agent; kubectl describe node)"
  else
    pods=$(k -n "$NS" get pods -l app=wren-agent -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.spec.nodeName}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep '^|' | cut -d'|' -f2-)
    while read -r node; do
      [ -n "$node" ] || continue
      count=$(printf '%s\n' "$pods" | grep -c "^$node|")
      if [ "$count" != "1" ]; then
        say_fail "node $node runs $count wren-agent pods; exactly one on every node"
        continue
      fi
      pod=$(printf '%s\n' "$pods" | grep "^$node|" | cut -d'|' -f2)
      if ! k -n "$NS" logs "$pod" 2>/dev/null | grep "wren-agent: watching $node\$" >/dev/null; then
        say_fail "the agent on node $node ($pod) does not report that it watches $node: $(k -n "$NS" logs "$pod" --tail=1 2>/dev/null | cut -d' ' -f2-)"
      fi
    done <<EOT
$nodes
EOT
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: DaemonSet wren-agent runs one agent on each of the three nodes, the control plane included, and the control plane keeps its taint"

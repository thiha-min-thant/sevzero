#!/usr/bin/env bash
# Grades k8s/networking/stay-on-the-node. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - externalTrafficPolicy, which is about traffic from outside the cluster
#   - sessionAffinity (one agent per collector, but any agent)
#   - a headless Service, or one Service per node
#   - hostNetwork or a hostPort on the agent, or the node's address in the
#     collector (the DaemonSets were not to be changed)
#   - recreating the Service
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
# pairs: one line per node, "node|agent pod|collector pod", for the pods that
# are not being deleted. A node without one of the two has an empty field.
pairs() {
  local pods
  pods=$(k -n "$NS" get pods -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.spec.nodeName}{"|"}{.metadata.labels.app}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep '^|' | cut -d'|' -f2-)
  while read -r node; do
    [ -n "$node" ] || continue
    printf '%s|%s|%s\n' "$node" \
      "$(printf '%s\n' "$pods" | grep "^$node|wren-agent|" | cut -d'|' -f3 | tr '\n' ' ' | sed 's/ $//')" \
      "$(printf '%s\n' "$pods" | grep "^$node|phoenix-collector|" | cut -d'|' -f3 | tr '\n' ' ' | sed 's/ $//')"
  done <<EOT
$(k get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
EOT
}

# 1. The DaemonSets as deployed: nonce, generation 1, a ready pod per node.
nodes=$(k get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -c .)
for ds in wren-agent phoenix-collector; do
  line=$(k -n "$NS" get ds "$ds" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.status.numberReady}' 2>/dev/null)
  IFS='|' read -r nonce generation ready <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "DaemonSet $ds in $NS is not the one that was deployed (recreated or missing); it was not to be touched"
  elif [ "$generation" != "1" ]; then
    say_fail "DaemonSet $ds in $NS was edited (generation $generation); it was not to be changed"
  elif [ "${ready:-0}" != "$nodes" ]; then
    say_fail "DaemonSet $ds has ${ready:-0} ready pods on $nodes nodes"
  fi
done

# 2. The Service: the deployed object, same selector and port, and in-cluster
#    traffic kept on the node.
line=$(k -n "$NS" get svc wren-agent -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.type}{"|"}{.spec.clusterIP}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}/{.spec.ports[*].targetPort}{"|"}{.spec.internalTrafficPolicy}{"|"}{.spec.sessionAffinity}' 2>/dev/null)
IFS='|' read -r nonce type ip selector ports policy affinity <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Service wren-agent is not the one that was deployed (recreated or missing); edit it in place"
else
  if [ "$type" != "ClusterIP" ] || [ "$ip" = "None" ] || [ "$selector" != '{"app":"wren-agent"}' ] || [ "$ports" != "8080/8080" ]; then
    say_fail "Service wren-agent's type, selector or port was changed (type $type, clusterIP $ip, selector $selector, port/targetPort $ports); only where its traffic may go changes"
  fi
  if [ "$policy" != "Local" ]; then
    say_fail "Service wren-agent's internalTrafficPolicy is ${policy:-unset}: traffic from a Pod is still sent to agents on every node"
  fi
  if [ "$affinity" != "None" ]; then
    say_fail "Service wren-agent has sessionAffinity $affinity; that ties a collector to one agent, not to the agent on its node, and was not asked for"
  fi
fi

# 3. It behaves: on every node, the collector's last five calls were all
#    answered by the agent of that node. kube-proxy needs a few seconds.
if [ "$fail" -eq 0 ]; then
  wrong=""
  for _ in $(seq 1 12); do
    wrong=""
    while IFS='|' read -r node agent collector; do
      [ -n "$node" ] || continue
      case "$agent$collector" in *' '*) wrong="$wrong $node(more than one agent or collector)"; continue ;; esac
      if [ -z "$agent" ] || [ -z "$collector" ]; then wrong="$wrong $node(agent or collector missing)"; continue; fi
      local_answers=$(k -n "$NS" logs "$collector" --tail=5 2>/dev/null | grep -c "ok: answered by $agent\$")
      if [ "$local_answers" != "5" ]; then
        wrong="$wrong $node($local_answers of 5 from its own agent)"
      fi
    done <<EOT
$(pairs)
EOT
    if [ -z "$wrong" ]; then break; fi
    sleep 3
  done
  if [ -n "$wrong" ]; then
    say_fail "not every collector's last five calls were answered by the agent on its own node:$wrong (kubectl -n $NS get pods -o wide; kubectl -n $NS logs <collector> --tail=5)"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: every collector is answered by the agent on its own node, through the Service wren-agent with internalTrafficPolicy Local; the DaemonSets are as they were"

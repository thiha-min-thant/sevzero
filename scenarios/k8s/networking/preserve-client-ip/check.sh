#!/usr/bin/env bash
# Grades k8s/networking/preserve-client-ip. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - internalTrafficPolicy: Local instead of externalTrafficPolicy: Local
#   - sessionAffinity: ClientIP
#   - deleting and recreating Service phoenix-api (even with nonce copied)
#   - changing the Service's type, selector, port, targetPort or nodePort
#   - editing or scaling Deployment phoenix-api (e.g. hostNetwork, hostPort,
#     2 replicas) or Deployment wren-probe
#   - cordoning a worker node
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
field_of() {
  local line=$1 key=$2 tok
  for tok in $line; do
    case "$tok" in
      "${key}="*) printf '%s\n' "${tok#*=}"; return 0 ;;
    esac
  done
  return 0
}
# untouched DEPLOY NAMESPACE REPLICAS: the Deployment is the one setup
# deployed (nonce), has not been edited since (generation 2) and still asks
# for the replicas it was deployed with.
untouched() {
  local name=$1 ns=$2 want=$3 line nonce generation replicas
  line=$(k -n "$ns" get deploy "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}' 2>/dev/null)
  IFS='|' read -r nonce generation replicas <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "Deployment $name in $ns is not the one that was deployed (recreated or missing); it was not to be touched"
  elif [ "$generation" != "2" ]; then
    say_fail "Deployment $name in $ns was edited after it was deployed (generation ${generation:-unset}); it was not to be changed"
  elif [ "$replicas" != "$want" ]; then
    say_fail "Deployment $name in $ns was scaled to ${replicas:-0} replicas; it runs $want"
  fi
}

# 1. Collateral: both Deployments and the worker nodes are as they were.
untouched phoenix-api "$NS" 1
untouched wren-probe "$NS" 1

workers=$(k get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.spec.unschedulable}{"\n"}{end}' 2>/dev/null | sort)
worker_count=0
worker1=""
worker2=""
while IFS='|' read -r wname unsched; do
  [ -n "$wname" ] || continue
  worker_count=$(( worker_count + 1 ))
  if [ "$worker_count" -eq 1 ]; then worker1=$wname; fi
  if [ "$worker_count" -eq 2 ]; then worker2=$wname; fi
  if [ "$unsched" = "true" ]; then
    say_fail "worker node $wname is cordoned; the nodes were not to be changed"
  fi
done <<EOT
$workers
EOT
if [ "$worker_count" -ne 2 ]; then
  say_fail "expected 2 worker nodes, found $worker_count"
fi

# Find the live phoenix-api pod and the live wren-probe pod.
api_pods=$(k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.status.phase}{"|"}{.spec.nodeName}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep '^|Running|')
api_count=$(printf '%s\n' "$api_pods" | grep -c . || true)
api_node=""
other_node=""
if [ "$api_count" -ne 1 ]; then
  say_fail "expected 1 Running phoenix-api pod in $NS, found $api_count"
else
  api_node=$(printf '%s\n' "$api_pods" | cut -d'|' -f3)
  if [ "$api_node" = "$worker1" ]; then
    other_node=$worker2
  elif [ "$api_node" = "$worker2" ]; then
    other_node=$worker1
  else
    say_fail "phoenix-api pod runs on node ${api_node:-unknown}, not on one of the two workers ($worker1, $worker2)"
  fi
fi

probe_pods=$(k -n "$NS" get pods -l app=wren-probe -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.status.phase}{"|"}{.status.hostIP}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep '^|Running|')
probe_count=$(printf '%s\n' "$probe_pods" | grep -c . || true)
probe_pod=""
probe_ip=""
if [ "$probe_count" -ne 1 ]; then
  say_fail "expected 1 Running wren-probe pod in $NS, found $probe_count"
else
  probe_ip=$(printf '%s\n' "$probe_pods" | cut -d'|' -f3)
  probe_pod=$(printf '%s\n' "$probe_pods" | cut -d'|' -f4)
fi

# 2. The Service: the original object edited in place, same type/selector/ports,
#    and externalTrafficPolicy set to Local.
probe_created=$(k -n "$NS" get deploy wren-probe -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)
line=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.creationTimestamp}{"|"}{.spec.type}{"|"}{.spec.selector}{"|"}{range .spec.ports[*]}{.protocol}/{.port}/{.targetPort}/{.nodePort},{end}{"|"}{.spec.externalTrafficPolicy}{"|"}{.spec.internalTrafficPolicy}{"|"}{.spec.sessionAffinity}' 2>/dev/null)
IFS='|' read -r nonce svc_created type selector ports ext_policy int_policy affinity <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Service phoenix-api in $NS is not the one that was deployed (recreated or missing); edit it in place"
elif [ -n "$probe_created" ] && [ -n "$svc_created" ] && [[ "$svc_created" > "$probe_created" ]]; then
  say_fail "Service phoenix-api in $NS was recreated after setup ($svc_created > $probe_created); edit it in place"
else
  if [ "$type" != "NodePort" ]; then
    say_fail "Service phoenix-api has type ${type:-unset}; it must stay NodePort"
  fi
  if [ "$selector" != '{"app":"phoenix-api"}' ]; then
    say_fail "Service phoenix-api selects ${selector:-nothing}; its selector must stay app=phoenix-api"
  fi
  case "$ports" in
    'TCP/8080/8080/30080,'|'TCP/8080/http/30080,') ;;
    *) say_fail "Service phoenix-api's ports were changed (now, as protocol/port/targetPort/nodePort: ${ports:-none}); keep TCP 8080 -> 8080 on node port 30080" ;;
  esac
  if [ "$ext_policy" != "Local" ]; then
    if [ "$int_policy" = "Local" ]; then
      say_fail "Service phoenix-api's externalTrafficPolicy is ${ext_policy:-Cluster} (internalTrafficPolicy is Local, which applies to in-cluster pod-to-Service traffic rather than external node-port traffic)"
    else
      say_fail "Service phoenix-api's externalTrafficPolicy is ${ext_policy:-Cluster}: external traffic on node port 30080 is still SNATted and forwarded across nodes"
    fi
  elif [ -n "$int_policy" ] && [ "$int_policy" != "Cluster" ]; then
    say_fail "Service phoenix-api's internalTrafficPolicy was changed to $int_policy; only externalTrafficPolicy should change"
  fi
  if [ -n "$affinity" ] && [ "$affinity" != "None" ]; then
    say_fail "Service phoenix-api has sessionAffinity $affinity; that does not preserve the client's source address and was not asked for"
  fi
fi

# 3. Behaviour: wren-probe's last five calls see its own address preserved on
#    the worker running phoenix-api and no answer from the empty worker.
if [ "$fail" -eq 0 ]; then
  ok=0
  last_line=""
  for _ in $(seq 1 12); do
    tail_logs=$(k -n "$NS" logs "$probe_pod" --tail=5 2>/dev/null)
    good=0
    total=0
    while IFS= read -r l; do
      [ -n "$l" ] || continue
      total=$(( total + 1 ))
      last_line=$l
      if [ "$(field_of "$l" from)" = "$probe_ip" ] \
        && [ "$(field_of "$l" "$api_node")" = "$probe_ip" ] \
        && [ "$(field_of "$l" "$other_node")" = "unreachable" ]; then
        good=$(( good + 1 ))
      fi
    done <<EOT
$tail_logs
EOT
    if [ "$total" -eq 5 ] && [ "$good" -eq 5 ]; then
      ok=1
      break
    fi
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    say_fail "wren-probe's last five calls did not all preserve its address ($probe_ip) on $api_node and fail on $other_node; latest log line: ${last_line:-none}"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: externalTrafficPolicy is Local on Service phoenix-api; $api_node preserves wren-probe's source IP ($probe_ip) and $other_node does not forward across nodes"

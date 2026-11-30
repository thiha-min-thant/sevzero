#!/usr/bin/env bash
# Grades k8s/scheduling/first-in-line. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - scaling phoenix-batch down, or editing it
#   - deleting a phoenix-batch Pod so that phoenix-api slips into the slot
#     (it runs, and nothing says it comes first next time)
#   - a third slot on the node
#   - a class that is the cluster's default, or that never preempts
#   - one of the system's classes for phoenix-api
#   - taking the slot out of phoenix-api's requests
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

: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR" || exit 2
# rolled_out DEPLOY NAMESPACE: every replica runs the current pod template
# and is available. Waits up to 45 s; changes nothing.
rolled_out() {
  kubectl -n "$2" rollout status "deploy/$1" --timeout=45s >/dev/null 2>&1 || return 1
  local line want updated available total
  line=$(k -n "$2" get deploy "$1" -o jsonpath='{.spec.replicas}{"|"}{.status.updatedReplicas}{"|"}{.status.availableReplicas}{"|"}{.status.replicas}' 2>/dev/null)
  IFS='|' read -r want updated available total <<EOT
$line
EOT
  [ -n "$want" ] && [ "$updated" = "$want" ] && [ "$available" = "$want" ] && [ "$total" = "$want" ]
}
# from_manifest FILE JSONPATH: a field of an object as its manifest has it,
# read with a client-side dry run (nothing is created).
from_manifest() {
  kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null
}
# live_pod APP: the name of the one pod with that app label that is not being
# deleted; nothing unless there is exactly one. kubectl logs deploy/NAME may
# pick a pod that a rollout has just replaced and that has not gone yet.
live_pod() {
  local pods
  pods=$(k -n "$NS" get pods -l "app=$1" -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep '^|' | cut -d'|' -f2)
  if [ "$(printf '%s\n' "$pods" | grep -c .)" -eq 1 ]; then
    printf '%s' "$pods"
  fi
}

C='{.spec.template.spec.containers[0]'
SLOT='ledger\.internal/slot'

# 1. The node offers what it offered, and the batch work is as it was.
slots=$(k get nodes -o jsonpath="{.items[*].status.allocatable.$SLOT}" 2>/dev/null)
if [ "$slots" != "2" ]; then
  say_fail "the cluster offers ${slots:-no} report slots, not the node's 2; the slots are what there is, the question is who gets one first"
fi
untouched phoenix-batch "$NS" 2

# 2. The class.
class=$(k get priorityclass ledger-critical -o jsonpath='{.value}{"|"}{.globalDefault}{"|"}{.preemptionPolicy}' 2>/dev/null)
value=${class%%|*}
if [ -z "$class" ]; then
  say_fail "there is no PriorityClass ledger-critical (kubectl get priorityclasses)"
else
  case "$value" in
    ''|*[!0-9]*|0) say_fail "PriorityClass ledger-critical has the value ${value:-none}; it has to be above the batch work's, which is 0" ;;
  esac
  case "$class" in
    *'|Never') say_fail "PriorityClass ledger-critical has preemptionPolicy Never: its Pods go to the front of the queue, and still wait until a slot becomes free by itself" ;;
  esac
fi
defaults=$(k get priorityclasses -o jsonpath='{range .items[*]}{.metadata.name}{"="}{.globalDefault}{" "}{end}' 2>/dev/null | tr ' ' '\n' | grep '=true$' | cut -d= -f1 | tr '\n' ' ')
if [ -n "${defaults% }" ]; then
  say_fail "PriorityClass ${defaults% } is the cluster's default now: every new Pod without a class gets its priority, the batch work's next Pods included"
fi

# 3. phoenix-api: the same Deployment and container, asking for the class.
line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}{.spec.template.spec.priorityClassName}{"|"}{.spec.template.spec.nodeName}' 2>/dev/null)
IFS='|' read -r nonce replicas asks pinned <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-api is not the one that was deployed (recreated or missing); edit it in place"
else
  if [ "$replicas" != "1" ]; then
    say_fail "phoenix-api was scaled to ${replicas:-0} replicas; it runs 1"
  fi
  fields='{.spec.template.spec.containers[*].image}{"|"}'"$C"'.command[2]}{"|"}'"$C"'.resources.limits.'"$SLOT"'}{"|"}'"$C"'.resources.requests.'"$SLOT"'}'
  reference=$(from_manifest manifests/20-phoenix-api.yaml "$fields")
  if [ -z "$reference" ]; then
    echo "check: could not read phoenix-api from the manifest" >&2
    exit 2
  fi
  if [ "$(k -n "$NS" get deploy phoenix-api -o jsonpath="$fields" 2>/dev/null)" != "$reference" ]; then
    say_fail "phoenix-api's image, command or slot was changed, or a container was added; it keeps all three and gets a priority"
  fi
  case "$asks" in
    ledger-critical) ;;
    '') say_fail "phoenix-api's pod template names no priority class; if it runs now, it runs until its Pod is replaced and then waits behind the batch work again" ;;
    system-*) say_fail "phoenix-api uses $asks, one of the system's own classes; it gets ledger-critical" ;;
    *) say_fail "phoenix-api's pod template names the priority class $asks, not ledger-critical" ;;
  esac
  if [ -n "$pinned" ]; then
    say_fail "phoenix-api's pod template sets nodeName, which goes past the scheduler; the scheduler is what makes room"
  fi
fi

# 4. It behaves: phoenix-api runs with the class's priority, and one replica
#    of the batch work waits.
if [ "$fail" -eq 0 ]; then
  if ! rolled_out phoenix-api "$NS"; then
    say_fail "phoenix-api is not running (kubectl -n $NS describe pod -l app=phoenix-api; kubectl -n $NS get events)"
  else
    pod=$(live_pod phoenix-api)
    facts=""
    if [ -n "$pod" ]; then
      facts=$(k -n "$NS" get pod "$pod" -o jsonpath='{.spec.priority}{"|"}{.status.phase}' 2>/dev/null)
    fi
    if [ "$facts" != "$value|Running" ]; then
      say_fail "phoenix-api's Pod does not run with the priority of ledger-critical (priority|phase: ${facts:-no single Pod}; the class's value: $value)"
    fi
    batch=""
    for _ in $(seq 1 10); do
      batch=$(k -n "$NS" get pods -l app=phoenix-batch -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.status.phase}{"\n"}{end}' 2>/dev/null | grep '^|' | cut -d'|' -f2 | sort | tr '\n' ' ')
      if [ "$batch" = "Pending Running " ]; then break; fi
      sleep 3
    done
    if [ "$batch" != "Pending Running " ]; then
      say_fail "phoenix-batch should have one Pod running and one waiting for a slot; its Pods are: ${batch:-none}"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-api runs with the priority of ledger-critical; the scheduler preempted batch work for it, and one replica of phoenix-batch waits for a slot"

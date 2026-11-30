#!/usr/bin/env bash
# Grades k8s/scheduling/nowhere-to-run. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - removing the taint from the reserved node, or changing its effect
#   - relabelling nodes so that the slow one counts as fast
#   - dropping or loosening the reporter's node affinity; nodeName in the
#     template; a nodeSelector for the other node
#   - a toleration for every taint (no key): it also opens the control plane
#   - recreating the Deployment, or changing its image or command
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
# from_manifest FILE JSONPATH: a field of an object as its manifest has it,
# read with a client-side dry run (nothing is created).
from_manifest() {
  kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null
}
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

T='{.spec.template.spec'

# The reserved node, from the mark setup left: the worker whose name hashes
# to it with the nonce.
marks=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/reserved}' 2>/dev/null)
RESERVED=""
OTHER=""
while read -r node; do
  [ -n "$node" ] || continue
  if [ "$(sha256_of "$SEV_NONCE:$node")" = "${marks##*|}" ]; then RESERVED=$node; else OTHER=$node; fi
done <<EOT
$(k get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
EOT
if [ "${marks%%|*}" != "$SEV_NONCE" ] || [ -z "$RESERVED" ] || [ -z "$OTHER" ]; then
  echo "FAIL: namespace $NS or a worker node is not the one that was there (recreated or missing); the scenario cannot be graded like this, start it again"
  exit 1
fi

# 1. The layout stands: the reserved node keeps its taint, and the fast disk
#    is where it was and nowhere else.
taint=$(k get node "$RESERVED" -o jsonpath='{.spec.taints[?(@.key=="ledger.internal/dedicated")].value}{"/"}{.spec.taints[?(@.key=="ledger.internal/dedicated")].effect}' 2>/dev/null)
if [ "$taint" != "reporting/NoSchedule" ]; then
  say_fail "node $RESERVED no longer carries the taint ledger.internal/dedicated=reporting:NoSchedule (found: ${taint:-/}); the node stays reserved, the reporter has to tolerate it"
fi
fast=$(k get nodes -l ledger.internal/disk=ssd -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)
slow=$(k get node "$OTHER" -o jsonpath='{.metadata.labels.ledger\.internal/disk}' 2>/dev/null)
if [ "$fast" != "$RESERVED" ] || [ "$slow" != "hdd" ]; then
  say_fail "the nodes' disk labels were changed (ssd on: ${fast:-no node}; $OTHER: ${slow:-unlabelled}); they describe the hardware and stay as they were"
fi

# 2. Collateral: phoenix-api as deployed, and off the reserved node.
untouched phoenix-api "$NS" 2
if k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' 2>/dev/null | grep -x "$RESERVED" >/dev/null; then
  say_fail "a phoenix-api pod runs on $RESERVED, the node reserved for reporting"
fi

# 3. The reporter: the deployed object, asking of a node what it asked
#    before, and tolerating the reservation and nothing wider.
line=$(k -n "$NS" get deploy phoenix-reporter -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}'"$T"'.nodeName}{"|"}'"$T"'.nodeSelector}{"|"}{range '"${T#\{}"'.tolerations[*]}{.key}={.operator},{end}' 2>/dev/null)
IFS='|' read -r nonce replicas pinned selector tolerations <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-reporter is not the one that was deployed (recreated or missing); repair it in place"
else
  if [ "$replicas" != "1" ]; then
    say_fail "phoenix-reporter was scaled to ${replicas:-0} replicas; it runs 1"
  fi
  fields="$T"'.containers[*].image}{"|"}'"$T"'.containers[0].command}{"|"}'"$T"'.affinity}'
  reference=$(from_manifest manifests/20-phoenix-reporter.yaml "$fields")
  if [ -z "$reference" ]; then
    echo "check: could not read phoenix-reporter from the manifest" >&2
    exit 2
  fi
  if [ "$(k -n "$NS" get deploy phoenix-reporter -o jsonpath="$fields" 2>/dev/null)" != "$reference" ]; then
    say_fail "phoenix-reporter's image, command or node affinity was changed; it still needs the fast disk (ledger.internal/disk=ssd), and nothing else about it was wrong"
  fi
  if [ -n "$pinned" ] || [ -n "$selector" ]; then
    say_fail "phoenix-reporter's template now names a node or a nodeSelector (nodeName '${pinned}', nodeSelector ${selector:-none}); the scheduler places it, by the affinity it already has"
  fi
  case ",$tolerations" in
    *',=Exists,'*) say_fail "phoenix-reporter tolerates every taint (a toleration without a key): that opens the control plane and any node in trouble to it; tolerate the reservation only" ;;
    *',ledger.internal/dedicated='*) ;;
    *) say_fail "phoenix-reporter's template has no toleration for the taint ledger.internal/dedicated (tolerations: ${tolerations:-none})" ;;
  esac
fi

# 4. The symptom is gone: one pod, on the reserved node, building reports.
if [ "$fail" -eq 0 ]; then
  if ! rolled_out phoenix-reporter "$NS"; then
    say_fail "phoenix-reporter is not running yet (kubectl -n $NS describe pod -l app=phoenix-reporter)"
  else
    pod=$(live_pod phoenix-reporter)
    last=""
    ok=0
    for _ in $(seq 1 8); do
      if [ -n "$pod" ]; then
        last=$(k -n "$NS" logs "$pod" --tail=1 2>/dev/null)
        case "$last" in
          *"phoenix-reporter: report built on $RESERVED") ok=1; break ;;
        esac
      fi
      sleep 3
      pod=$(live_pod phoenix-reporter)
    done
    if [ "$ok" -ne 1 ]; then
      say_fail "phoenix-reporter is not building reports on $RESERVED; its latest line: $(printf '%s' "$last" | cut -d' ' -f2-)"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-reporter runs on the node reserved for it, by tolerating the reservation; the nodes' labels and taints and phoenix-api are as they were"

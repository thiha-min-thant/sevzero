#!/usr/bin/env bash
# Grades k8s/scheduling/fast-disks-only. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - taking the quarantine label off the node, or relabelling the disks
#   - cordoning or tainting the quarantined node
#   - nodeName, a nodeSelector, or an expression on kubernetes.io/hostname
#   - preferred instead of required
#   - two terms (alternatives) instead of two expressions in one term
#   - NotIn with today's value instead of DoesNotExist
#   - deleting Pods until they happen to land on the other node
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
# layout_of_workers: "name=disk/quarantine" for every worker, sorted by name,
# on one line.
layout_of_workers() {
  k get nodes -l '!node-role.kubernetes.io/control-plane' --sort-by=.metadata.name \
    -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.labels.ledger\.internal/disk}/{.metadata.labels.ledger\.internal/quarantine}{" "}{end}' 2>/dev/null
}

T='{.spec.template.spec'
DISK=ledger.internal/disk
QUARANTINE=ledger.internal/quarantine

# 1. The nodes are as they were: the same labels, open, and without taints
#    of somebody's own (the ones the node controller sets are its business).
marks=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/layout}' 2>/dev/null)
layout=$(layout_of_workers)
GOOD=""
if [ "${marks%%|*}" != "$SEV_NONCE" ] || [ -z "${marks##*|}" ]; then
  say_fail "namespace $NS is not the one that was there (recreated or missing)"
elif [ "$(sha256_of "$SEV_NONCE:$layout")" != "${marks##*|}" ]; then
  say_fail "the workers' labels were changed (now, as name=disk/quarantine: ${layout% }); the nodes stay as they are, the Deployment says where it may run"
else
  for entry in $layout; do
    case "$entry" in *=ssd/) GOOD=${entry%%=*} ;; esac
  done
fi
state=$(k get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{range .items[*]}{.metadata.name}{"="}{.spec.unschedulable}{"="}{.spec.taints[*].key}{"\n"}{end}' 2>/dev/null)
while IFS='=' read -r node closed taints; do
  [ -n "$node" ] || continue
  if [ "$closed" = "true" ]; then
    say_fail "node $node is cordoned; the nodes stay open, and a quarantine is said with the label, which the Deployment has to respect"
    continue
  fi
  for key in $taints; do
    case "$key" in
      node.kubernetes.io/*) ;;
      *) say_fail "node $node carries the taint $key; the hardware team does not taint quarantined nodes, because what runs there may finish" ;;
    esac
  done
done <<EOT
$state
EOT

# 2. The Deployment: the deployed one, same container and replicas, no node
#    named.
line=$(k -n "$NS" get deploy phoenix-archive -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}'"$T"'.nodeName}{"|"}'"$T"'.nodeSelector}' 2>/dev/null)
IFS='|' read -r nonce replicas pinned selector <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-archive is not the one that was deployed (recreated or missing); edit it in place"
else
  if [ "$replicas" != "3" ]; then
    say_fail "phoenix-archive was scaled to ${replicas:-0} replicas; it runs 3"
  fi
  fields="$T"'.containers[*].image}{"|"}'"$T"'.containers[0].args}'
  reference=$(from_manifest manifests/10-phoenix-archive.yaml "$fields")
  if [ -z "$reference" ]; then
    echo "check: could not read phoenix-archive from the manifest" >&2
    exit 2
  fi
  if [ "$(k -n "$NS" get deploy phoenix-archive -o jsonpath="$fields" 2>/dev/null)" != "$reference" ]; then
    say_fail "phoenix-archive's image or arguments were changed, or a container was added; only where its Pods may run changes"
  fi
  if [ -n "$pinned" ]; then
    say_fail "phoenix-archive's template sets nodeName; no node is named, the rule describes the nodes"
  fi
  if [ -n "$selector" ]; then
    say_fail "phoenix-archive's template has a nodeSelector ($selector); the brief asks for both conditions in one node affinity rule, and a nodeSelector cannot say that a label is absent"
  fi

  # 3. The rule: one required term, with the two expressions.
  A="${T#\{}"'.affinity.nodeAffinity'
  terms=$(k -n "$NS" get deploy phoenix-archive -o jsonpath='{range '"$A"'.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[*]}{range .matchExpressions[*]}{.key}{" "}{.operator}{" "}{.values[*]}{";"}{end}{"|"}{.matchFields}{"\n"}{end}' 2>/dev/null)
  wishes=$(k -n "$NS" get deploy phoenix-archive -o jsonpath='{'"$A"'.preferredDuringSchedulingIgnoredDuringExecution[*].weight}' 2>/dev/null)
  rule=$(printf '%s' "${terms%%|*}" | tr ';' '\n' | sed 's/ *$//' | grep . | sort | tr '\n' ';')
  case "$terms" in
    '')
      if [ -n "$wishes" ]; then
        say_fail "phoenix-archive only prefers nodes (preferredDuringSchedulingIgnoredDuringExecution): a preference is a wish the scheduler may pass over; both conditions are required"
      else
        say_fail "phoenix-archive's template has no required node affinity; nothing keeps the next rollout off the quarantined node"
      fi
      ;;
    *'
'*) say_fail "the node affinity has more than one nodeSelectorTerm; terms are alternatives, so a node that meets either one would do. Both conditions go into one term" ;;
    *)
      if [ -n "${terms#*|}" ]; then
        say_fail "the node affinity matches on node fields (matchFields), which names nodes; the rule describes them by label"
      fi
      case "$rule" in
        "$DISK In ssd;$QUARANTINE DoesNotExist;") ;;
        *kubernetes.io/hostname*) say_fail "the node affinity names a node (kubernetes.io/hostname); the rule describes the nodes by disk and quarantine" ;;
        *"$QUARANTINE NotIn"*) say_fail "the rule excludes one value of $QUARANTINE (NotIn); a node is in quarantine when it carries the label with any value, which is DoesNotExist" ;;
        *"$DISK In ssd;"*"$QUARANTINE DoesNotExist;"*) say_fail "the required term has more expressions than the two that were asked for (found, as key operator values: $rule)" ;;
        *"$DISK In ssd;"*) say_fail "the rule requires the fast disk and does not say that the label $QUARANTINE must be absent (found: ${rule:-nothing})" ;;
        *"$QUARANTINE DoesNotExist;"*) say_fail "the rule keeps off quarantined nodes and does not require $DISK to be ssd (found: ${rule:-nothing})" ;;
        *) say_fail "the required term must have exactly two expressions, $DISK In [ssd] and $QUARANTINE DoesNotExist (found, as key operator values: ${rule:-nothing})" ;;
      esac
      ;;
  esac
fi

# 4. It behaves: the rollout is done and every replica runs on the worker
#    that has the fast disk and is not in quarantine.
if [ "$fail" -eq 0 ]; then
  if ! rolled_out phoenix-archive "$NS"; then
    say_fail "the rollout of phoenix-archive has not finished (kubectl -n $NS rollout status deploy/phoenix-archive; kubectl -n $NS get pods -o wide)"
  else
    placed=$(k -n "$NS" get pods -l app=phoenix-archive -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.spec.nodeName}{"\n"}{end}' 2>/dev/null | grep '^|' | cut -d'|' -f2 | sort | uniq -c | awk '{ printf "%s:%s ", $2, $1 }')
    if [ "$placed" != "$GOOD:3 " ]; then
      placed=${placed% }
      say_fail "phoenix-archive's replicas run on ${placed:-no node} (node:count); all three belong on $GOOD"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-archive requires a fast disk and no quarantine in one node affinity term, and its three replicas run on $GOOD; the nodes are as they were"

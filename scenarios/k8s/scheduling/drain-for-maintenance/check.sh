#!/usr/bin/env bash
# Grades k8s/scheduling/drain-for-maintenance. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - cordon alone (the workloads are still on the node)
#   - deleting the node, or cordoning the other worker as well
#   - deleting the budget, or scaling phoenix-api down, to get the drain
#     through
#   - taking the service down on the way (the caller's whole log is read,
#     and it has to be the log of the pod that was there from the start)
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
# caller_pod: the name of phoenix-web's pod, if it is the one setup recorded
# (a hash of its UID with the nonce, on the namespace), is not being deleted
# and its container has never restarted. Only that pod's log is the record
# of every call since the scenario started; a replacement's log starts
# clean. Prints nothing otherwise.
caller_pod() {
  local lines mark uid deleted restarts name
  lines=$(k -n "$NS" get pods -l app=phoenix-web -o jsonpath='{range .items[*]}{.metadata.uid}{"|"}{.metadata.deletionTimestamp}{"|"}{.status.containerStatuses[0].restartCount}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null)
  mark=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/caller}' 2>/dev/null)
  while IFS='|' read -r uid deleted restarts name; do
    if [ -n "$uid" ] && [ -n "$mark" ] && [ -z "$deleted" ] && [ "$restarts" = "0" ] \
      && [ "$(sha256_of "$SEV_NONCE:$uid")" = "$mark" ]; then
      printf '%s' "$name"
      return
    fi
  done <<EOT
$lines
EOT
}
# missed_calls POD WHAT: one FAIL line if the pod's log, read whole, holds a
# failed call. The log starts with the caller's first answer and nothing in
# it is forgiven with time, so this is every call since the scenario started.
missed_calls() {
  local record missed
  record=$(k -n "$NS" logs "$1" 2>/dev/null)
  if [ -z "$record" ]; then
    say_fail "could not read phoenix-web's log (kubectl -n $NS logs $1); run the check again"
    return
  fi
  missed=$(printf '%s\n' "$record" | grep 'unreachable')
  if [ -n "$missed" ]; then
    say_fail "phoenix-web logged $(printf '%s\n' "$missed" | grep -c .) failed calls since the scenario started, from $(printf '%s\n' "$missed" | sed -n '1p' | cut -d' ' -f1) to $(printf '%s\n' "$missed" | tail -n 1 | cut -d' ' -f1): $2. Its log is the record and keeps them: stop the scenario and start it again to do it without a gap"
  fi
}

# The node under maintenance, from the mark setup left.
marks=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/maintenance}' 2>/dev/null)
TARGET=""
OTHERS=""
while read -r node; do
  [ -n "$node" ] || continue
  if [ "$(sha256_of "$SEV_NONCE:$node")" = "${marks##*|}" ]; then TARGET=$node; else OTHERS="$OTHERS $node"; fi
done <<EOT
$(k get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
EOT
if [ "${marks%%|*}" != "$SEV_NONCE" ]; then
  echo "FAIL: namespace $NS is not the one that was there (recreated or missing); the scenario cannot be graded like this, start it again"
  exit 1
fi

untouched phoenix-api "$NS" 4
untouched phoenix-web "$NS" 1
untouched wren-cache "$NS" 1
line=$(k -n "$NS" get pdb phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}' 2>/dev/null)
if [ "$line" != "$SEV_NONCE|1" ]; then
  say_fail "PodDisruptionBudget phoenix-api was changed, recreated or deleted; the maintenance has to respect it as it is"
fi
CALLER=$(caller_pod)
if [ -z "$CALLER" ]; then
  say_fail "phoenix-web's pod is not the one that has been calling since the scenario started (deleted, or its container restarted), so its log no longer covers the maintenance. phoenix-web was not to be touched: stop the scenario and start it again"
fi

# 1. The node: still in the cluster, closed to new Pods; the others open.
if [ -z "$TARGET" ]; then
  say_fail "the node that was to be taken out of service is no longer in the cluster; it stays, unschedulable, until the maintenance is over"
else
  if [ "$(k get node "$TARGET" -o jsonpath='{.spec.unschedulable}' 2>/dev/null)" != "true" ]; then
    say_fail "node $TARGET still accepts new Pods (kubectl get nodes shows no SchedulingDisabled for it)"
  fi
  # 2. Nothing is left on it but what a DaemonSet runs there.
  left=$(k get pods -A --field-selector "spec.nodeName=$TARGET" -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.ownerReferences[0].kind}{"|"}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | grep '^|' | grep -v '^|DaemonSet|' | cut -d'|' -f3 | tr '\n' ' ')
  if [ -n "${left% }" ]; then
    say_fail "these Pods still run on $TARGET and could run elsewhere: ${left% }"
  fi
fi
for node in $OTHERS; do
  if [ "$(k get node "$node" -o jsonpath='{.spec.unschedulable}' 2>/dev/null)" = "true" ]; then
    say_fail "node $node was closed to new Pods as well; only $TARGET goes out of service"
  fi
done

# 3. Everything that moved runs again, and the service is answering.
if [ "$fail" -eq 0 ]; then
  for d in phoenix-api wren-cache; do
    if ! rolled_out "$d" "$NS"; then
      say_fail "$d has not all its replicas available again (kubectl -n $NS get pods -o wide)"
    fi
  done
  if ! k -n "$NS" logs "$CALLER" --tail=1 2>/dev/null | grep 'ok: answered by phoenix-api-' >/dev/null; then
    say_fail "phoenix-web's latest call was not answered"
  fi
fi

# The record, read last so that nothing logged while this check was waiting
# is passed over, and read even when something above failed: a missed call
# cannot be put right, so the trainee hears of it at once.
if [ -n "$CALLER" ]; then
  missed_calls "$CALLER" "the maintenance took the service down"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: $TARGET is out of service with nothing on it but DaemonSet pods, everything else runs on the other nodes, and phoenix-web did not miss a call"

#!/usr/bin/env bash
# Grades k8s/control-plane/pending-forever. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - a second scheduler (a Deployment, or another static pod)
#   - pods placed by hand, or nodeName added to the Deployment
#   - other flags than the scheduler was installed with (a kubeconfig copied
#     to the wrong name, leader election switched off, another config)
#   - deleting the scheduler's mirror pod (it comes back as broken as before)
#   - recreating namespace ledger or the Deployment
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

NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
if [ -z "$NODE" ]; then
  echo "check: could not read the node's name" >&2
  exit 2
fi
SCHEDULER=kube-scheduler-$NODE

untouched phoenix-api "$NS" 2

# 1. One scheduler, the one the cluster was installed with, and it is up.
schedulers=$(k get pods -A -l component=kube-scheduler -o jsonpath='{range .items[*]}{.metadata.namespace}{"/"}{.metadata.name}{"\n"}{end}' 2>/dev/null)
if [ "$schedulers" != "kube-system/$SCHEDULER" ]; then
  say_fail "expected exactly one scheduler pod, kube-system/$SCHEDULER; found: $(printf '%s' "$schedulers" | tr '\n' ' ')"
fi
# A scheduler that has just been started places pods at once and is reported
# ready some ten seconds later, when its startup probe has passed.
line=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
  line=$(k -n kube-system get pod "$SCHEDULER" -o jsonpath='{.status.containerStatuses[0].ready}{"|"}{.status.containerStatuses[0].state.waiting.reason}{"|"}{.status.containerStatuses[0].restartCount}' 2>/dev/null)
  case "$line" in
    'true|'*) break ;;
    *'|CrashLoopBackOff|'*) break ;;
  esac
  sleep 3
done
case "$line" in
  'true|'*) ;;
  *'|CrashLoopBackOff|'*) say_fail "the scheduler keeps exiting (CrashLoopBackOff): kubectl -n kube-system logs $SCHEDULER says why it stops" ;;
  *) say_fail "the scheduler is not ready: kubectl -n kube-system get pod $SCHEDULER, and its log, say why" ;;
esac

# 2. Repaired, not worked around: the flags are the ones it was installed
#    with. The mark was made from them before the fault was injected.
marks=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/scheduler}' 2>/dev/null)
flags=$(k -n kube-system get pod "$SCHEDULER" -o jsonpath='{.spec.containers[0].command}' 2>/dev/null)
if [ "${marks%%|*}" != "$SEV_NONCE" ] || [ -z "${marks##*|}" ]; then
  say_fail "namespace $NS is not the one that was there (recreated or missing)"
elif [ "$(sha256_of "$SEV_NONCE:$flags")" != "${marks##*|}" ]; then
  say_fail "the scheduler does not run with the flags it was installed with; put its manifest right instead of working around it. It runs: $flags"
fi

# 3. It leads, and it placed the release.
holder=$(k -n kube-system get lease kube-scheduler -o jsonpath='{.spec.holderIdentity}' 2>/dev/null)
case "$holder" in
  "${NODE}_"*) ;;
  *) say_fail "the scheduler's leader lease is held by '${holder:-nobody}', not by the scheduler on $NODE" ;;
esac
if [ "$fail" -eq 0 ]; then
  if ! kubectl -n "$NS" rollout status deploy/phoenix-api --timeout=45s >/dev/null 2>&1; then
    placed=$(k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' 2>/dev/null | grep -c .)
    say_fail "phoenix-api is not up yet: $placed of its 2 pods have a node (kubectl -n $NS get pods)"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the scheduler runs with its own flags again, leads, and placed phoenix-api's pods"

#!/usr/bin/env bash
# Grades k8s/workloads/rolling-without-a-dip. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - setting RELEASE under the old strategy (phoenix-web logged the outage)
#   - numbers that allow a dip (maxUnavailable above 0) or a larger surge
#   - the strategy changed and no update made
#   - recreating the Deployment; scaling it; restarting phoenix-web by
#     editing it
#   - deleting phoenix-web's pod to start its log afresh, or waiting for
#     failed calls to scroll away (the caller's whole log is read)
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

untouched phoenix-web "$NS" 1
CALLER=$(caller_pod)
if [ -z "$CALLER" ]; then
  say_fail "phoenix-web's pod is not the one that has been calling since the scenario started (deleted, or its container restarted), so its log no longer covers your change. phoenix-web was not to be touched: stop the scenario and start it again"
fi
line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}{.spec.strategy.type}{"|"}{.spec.strategy.rollingUpdate.maxUnavailable}{"|"}{.spec.strategy.rollingUpdate.maxSurge}{"|"}{.spec.template.spec.containers[*].image}{"|"}{.spec.template.spec.containers[0].env[?(@.name=="RELEASE")].value}' 2>/dev/null)
IFS='|' read -r nonce replicas strategy unavailable surge image release <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-api is not the one that was deployed (recreated or missing); edit it in place"
fi
if [ "$replicas" != "4" ] || [ "$image" != "registry.k8s.io/e2e-test-images/agnhost:2.57" ]; then
  say_fail "phoenix-api's replica count or image was changed (replicas ${replicas:-0}, image ${image:-none})"
fi
if [ "$strategy" != "RollingUpdate" ]; then
  say_fail "the update strategy is '${strategy:-unset}'; only RollingUpdate replaces pods a few at a time"
else
  case "$unavailable" in
    0|0%) ;;
    *) say_fail "maxUnavailable is '${unavailable:-unset}': an update may then take pods away before their replacements are ready, which leaves fewer than four available" ;;
  esac
  case "$surge" in
    1|25%) ;;
    *) say_fail "maxSurge is '${surge:-unset}': never more than five pods at once means one extra pod (1, or 25% of four)" ;;
  esac
fi
if [ "$release" != "2" ]; then
  say_fail "the container's RELEASE variable is '${release:-unset}'; the update to make is RELEASE=2"
fi

# It behaved: the update is out and the caller is being answered. Whether a
# call was missed on the way is the record's verdict, below.
if [ "$fail" -eq 0 ]; then
  if ! rolled_out phoenix-api "$NS"; then
    say_fail "the rollout of phoenix-api has not finished (kubectl -n $NS rollout status deploy/phoenix-api)"
  elif ! k -n "$NS" logs "$CALLER" --tail=1 2>/dev/null | grep 'ok: answered by phoenix-api-' >/dev/null; then
    say_fail "phoenix-web's latest call was not answered"
  fi
fi

# The record, read last so that nothing logged while this check was waiting
# is passed over, and read even when something above failed: a missed call
# cannot be put right, so the trainee hears of it at once.
if [ -n "$CALLER" ]; then
  missed_calls "$CALLER" "an update took the service down"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-api rolls one pod at a time with none unavailable, RELEASE=2 is out, and phoenix-web did not miss a call"

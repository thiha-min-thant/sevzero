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
#
# What it cannot tell: an outage older than the caller's last 150 lines
# (about three minutes). The FAIL line says so.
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

untouched phoenix-web "$NS" 1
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

# It behaved: the update is out and the caller saw nothing of it.
if [ "$fail" -eq 0 ]; then
  if ! rolled_out phoenix-api "$NS"; then
    say_fail "the rollout of phoenix-api has not finished (kubectl -n $NS rollout status deploy/phoenix-api)"
  fi
  recent=$(k -n "$NS" logs deploy/phoenix-web --tail=150 2>/dev/null)
  failed=$(printf '%s\n' "$recent" | grep -c 'unreachable')
  if [ "$failed" -gt 0 ]; then
    say_fail "phoenix-web logged $failed failed calls among its last 150: an update took the service down. Those lines leave the window in about three minutes; an update under a correct strategy adds none"
  elif ! printf '%s\n' "$recent" | tail -n 1 | grep -q 'ok: answered by phoenix-api-'; then
    say_fail "phoenix-web's latest call was not answered"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-api rolls one pod at a time with none unavailable, RELEASE=2 is out, and phoenix-web did not miss a call"

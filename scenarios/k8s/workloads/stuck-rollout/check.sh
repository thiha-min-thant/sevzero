#!/usr/bin/env bash
# Grades k8s/workloads/stuck-rollout. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - deleting the stuck pod or its ReplicaSet (the Deployment makes them again)
#   - pausing the rollout, or scaling the Deployment
#   - deleting and recreating the Deployment
#   - "fixing forward" to some other image or template instead of going back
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

IMAGE=registry.k8s.io/e2e-test-images/agnhost:2.57

untouched phoenix-web "$NS" 1

line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/before-release}{"|"}{.spec.replicas}{"|"}{.spec.paused}{"|"}{.spec.template.spec.containers[*].image}' 2>/dev/null)
IFS='|' read -r nonce before replicas paused image <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ] || [ -z "$before" ]; then
  say_fail "Deployment phoenix-api is not the one that was deployed (recreated or missing); a rollout is undone in place"
else
  if [ "$replicas" != "3" ]; then
    say_fail "phoenix-api was scaled to ${replicas:-0} replicas; it runs 3"
  fi
  if [ "$paused" = "true" ]; then
    say_fail "the rollout is paused, not undone; the failed release is still the Deployment's template"
  fi
  if [ "$image" != "$IMAGE" ]; then
    say_fail "phoenix-api's template still names '${image:-nothing}', not the image that ran before the release"
  fi

  # Exactly one ReplicaSet wants pods, and it is the one from before the
  # release: same name, so the same pod template, not a look-alike.
  sets=$(k -n "$NS" get rs -l app=phoenix-api -o jsonpath='{range .items[*]}{.metadata.name}|{.spec.replicas}|{.status.readyReplicas}{"\n"}{end}' 2>/dev/null)
  active=0
  while IFS='|' read -r name want ready; do
    [ -n "$name" ] || continue
    [ "${want:-0}" -gt 0 ] || continue
    active=$(( active + 1 ))
    if [ "$name" != "$before" ]; then
      say_fail "ReplicaSet $name still asks for $want pods; it is not the revision from before the release ($before)"
    elif [ "${ready:-0}" != "3" ]; then
      say_fail "ReplicaSet $name has ${ready:-0} of 3 pods Ready"
    fi
  done <<EOT
$sets
EOT
  if [ "$active" -eq 0 ]; then
    say_fail "no ReplicaSet of phoenix-api is running pods"
  fi
fi

reasons=$(k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{.items[*].status.containerStatuses[*].state.waiting.reason}' 2>/dev/null)
case "$reasons" in
  *ErrImagePull*|*ImagePullBackOff*) say_fail "a pod of the failed release is still trying to pull its image" ;;
esac

if [ "$fail" -eq 0 ]; then
  if ! kubectl -n "$NS" rollout status deploy/phoenix-api --timeout=30s >/dev/null 2>&1; then
    say_fail "kubectl rollout status still does not report phoenix-api as rolled out"
  fi
  if ! k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null | grep 'ok: phoenix-api answered' >/dev/null; then
    say_fail "phoenix-web's latest call to phoenix-api failed"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-api is back on the revision from before the release, with nothing of the failed release left"

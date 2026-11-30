#!/usr/bin/env bash
# Grades k8s/workloads/canary-by-replicas. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - changing the share by scaling or relabelling the stable Deployment
#   - editing the Service (selector, ports, type)
#   - a canary whose selector is app=phoenix-api alone (it claims stable pods)
#   - a canary that carries the label but does not answer on 8080
#   - more than one canary pod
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

# 1. What was there was not changed.
untouched phoenix-api "$NS" 4
untouched phoenix-web "$NS" 1
svc=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}{"|"}{.spec.ports[*].targetPort}' 2>/dev/null)
if [ "$svc" != 'ClusterIP|{"app":"phoenix-api"}|8080|8080' ]; then
  say_fail "Service phoenix-api was changed (now: ${svc:-missing}); the canary takes its share through the Service as it is"
fi

# 2. The canary is the Deployment the brief describes.
line=$(k -n "$NS" get deploy phoenix-api-canary -o jsonpath='{.spec.replicas}{"|"}{.status.readyReplicas}{"|"}{.spec.selector.matchLabels.track}{"|"}{.spec.template.metadata.labels.app}{"|"}{.spec.template.metadata.labels.track}{"|"}{.spec.template.spec.containers[*].image}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no Deployment phoenix-api-canary in $NS"
else
  IFS='|' read -r replicas ready seltrack app track image <<EOT
$line
EOT
  if [ "$replicas" != "1" ]; then
    say_fail "phoenix-api-canary asks for ${replicas:-0} replicas; one pod beside four is the fifth that was asked for"
  fi
  if [ "$app" != "phoenix-api" ] || [ "$track" != "canary" ]; then
    say_fail "the canary's pods must carry app=phoenix-api and track=canary (now: app=${app:-unset}, track=${track:-unset})"
  fi
  if [ "$seltrack" != "canary" ]; then
    say_fail "the canary's selector does not include track=canary, so it also matches the stable pods and the two Deployments will fight over them"
  fi
  if [ "$image" != "$IMAGE" ]; then
    say_fail "the canary runs '${image:-nothing}'; it is the same image as phoenix-api ($IMAGE)"
  fi
  if [ "${ready:-0}" != "1" ]; then
    say_fail "the canary pod is not Ready (kubectl -n $NS get pods -l track=canary)"
  fi
fi

# 3. The Service spreads over five pods, one of them the canary.
behind=$(k -n "$NS" get endpointslices -l kubernetes.io/service-name=phoenix-api \
  -o jsonpath='{.items[*].endpoints[?(@.conditions.ready==true)].addresses[*]}' 2>/dev/null | tr ' ' '\n' | grep -c .)
canary_ip=$(k -n "$NS" get pods -l app=phoenix-api,track=canary --field-selector=status.phase=Running -o jsonpath='{.items[*].status.podIP}' 2>/dev/null)
if [ "$fail" -eq 0 ]; then
  if [ "$behind" != "5" ]; then
    say_fail "Service phoenix-api has $behind ready endpoints; four stable pods and one canary make 5"
  fi
  if [ "$(printf '%s\n' "$canary_ip" | wc -w)" -gt 1 ]; then
    say_fail "more than one canary pod is running: $canary_ip"
  fi
fi

# 4. It behaves: the canary answers real calls, and no call fails because of it.
if [ "$fail" -eq 0 ]; then
  seen=0
  for _ in $(seq 1 15); do
    if k -n "$NS" logs deploy/phoenix-web --tail=60 2>/dev/null | grep 'ok: answered by phoenix-api-canary-' >/dev/null; then
      seen=1
      break
    fi
    sleep 3
  done
  if [ "$seen" -ne 1 ]; then
    say_fail "phoenix-web has not been answered by a canary pod in its last 60 calls"
  fi
  if k -n "$NS" logs deploy/phoenix-web --tail=15 2>/dev/null | grep 'unreachable' >/dev/null; then
    say_fail "calls through the Service are failing since the canary joined; does it answer on port 8080 like phoenix-api?"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: one canary pod shares the phoenix-api Service with four stable pods, and nothing that was there was changed"

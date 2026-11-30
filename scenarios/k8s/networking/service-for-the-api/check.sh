#!/usr/bin/env bash
# Grades k8s/networking/service-for-the-api. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - a selector of app=phoenix alone (workers answer as well)
#   - relabelling the workers, or scaling them to zero, to get them out
#   - targetPort 8080 instead of the port's name
#   - no session affinity (the answers come from all three pods)
#   - a NodePort or headless Service; pointing phoenix-web somewhere else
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

untouched phoenix-api "$NS" 3
untouched phoenix-worker "$NS" 2
untouched phoenix-web "$NS" 1

line=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.type}{"|"}{.spec.clusterIP}{"|"}{.spec.ports[*].port}{"|"}{.spec.ports[0].targetPort}{"|"}{.spec.sessionAffinity}{"|"}{.spec.sessionAffinityConfig.clientIP.timeoutSeconds}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no Service phoenix-api in $NS"
else
  IFS='|' read -r type cluster_ip ports target affinity timeout <<EOT
$line
EOT
  if [ "$type" != "ClusterIP" ] || [ "$cluster_ip" = "None" ] || [ -z "$cluster_ip" ]; then
    say_fail "the Service is of type ${type:-unset} with clusterIP ${cluster_ip:-unset}; asked for: an ordinary ClusterIP Service"
  fi
  if [ "$ports" != "80" ]; then
    say_fail "the Service's ports are '${ports:-none}'; asked for: port 80 and no other"
  fi
  if [ "$target" != "http" ]; then
    say_fail "targetPort is '${target:-unset}'; it has to name the pods' port (http), so that the Service follows if the number ever changes"
  fi
  if [ "$affinity" != "ClientIP" ] || [ "$timeout" != "600" ]; then
    say_fail "session affinity is ${affinity:-None} with a timeout of ${timeout:-no} seconds; asked for: ClientIP, 600"
  fi

  # Who is behind it, as the control plane worked it out from the selector.
  behind=$(k -n "$NS" get endpointslices -l kubernetes.io/service-name=phoenix-api -o jsonpath='{range .items[*]}{range .endpoints[*]}{.targetRef.name}{"\n"}{end}{end}' 2>/dev/null)
  api_pods=$(printf '%s\n' "$behind" | grep -c '^phoenix-api-')
  others=$(printf '%s\n' "$behind" | grep -v '^phoenix-api-' | grep -c .)
  if [ "$others" -gt 0 ]; then
    say_fail "the Service also sends to $others pods that are not api pods; its selector has to tell api from worker"
  fi
  if [ "$api_pods" -ne 3 ]; then
    say_fail "the Service has $api_pods of the three api pods behind it (kubectl -n $NS get endpointslices)"
  fi
fi

# It behaves: the caller is answered, always by the same pod.
if [ "$fail" -eq 0 ]; then
  answered=0
  pods=0
  last=""
  for _ in 1 2 3 4; do
    recent=$(k -n "$NS" logs deploy/phoenix-web --tail=8 2>/dev/null)
    last=$(printf '%s\n' "$recent" | tail -n 1 | cut -d' ' -f2-)
    answered=$(printf '%s\n' "$recent" | grep -c 'ok: answered by phoenix-api-')
    pods=$(printf '%s\n' "$recent" | sed -n 's/.*ok: answered by \(phoenix-api-[a-z0-9-]*\)$/\1/p' | sort -u | grep -c .)
    if [ "$answered" -eq 8 ] && [ "$pods" -eq 1 ]; then break; fi
    sleep 3
  done
  if [ "$answered" -ne 8 ]; then
    say_fail "only $answered of phoenix-web's last eight calls were answered by an api pod (latest: ${last:-nothing}). The cluster's DNS remembers for up to half a minute that the name did not exist: give it that long after creating the Service"
  elif [ "$pods" -ne 1 ]; then
    say_fail "phoenix-web's last eight calls were answered by $pods different pods; with session affinity one client stays on one pod"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-api is a ClusterIP Service on port 80 for the three api pods, and phoenix-web stays on one of them"

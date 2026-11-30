#!/usr/bin/env bash
# Grades k8s/networking/one-in-three. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - scaling the canary to zero, deleting it, or relabelling its template
#   - relabelling the canary pod by hand (its ReplicaSet makes another)
#   - pointing the Service at port 9090, or turning it into another type
#   - deleting the canary's own Service
#   - editing or recreating phoenix-api or phoenix-web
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

# 1. Nobody's Deployment was changed: the canary still runs, with its
#    labels, next to the stable pods.
untouched phoenix-api "$NS" 2
untouched phoenix-api-canary "$NS" 1
untouched phoenix-web "$NS" 1

ips_of() {
  k -n "$NS" get pods -l "$1" --field-selector=status.phase=Running \
    -o jsonpath='{range .items[*]}{.status.podIP}{"\n"}{end}' 2>/dev/null | grep -v '^$' | sort
}
ready_endpoints() {
  k -n "$NS" get endpointslices -l "kubernetes.io/service-name=$1" \
    -o jsonpath='{.items[*].endpoints[?(@.conditions.ready==true)].addresses[*]}' 2>/dev/null | tr ' ' '\n' | grep -v '^$' | sort
}
stable=$(ips_of app=phoenix-api,track=stable)
canary=$(ips_of app=phoenix-api,track=canary)
if [ "$(printf '%s\n' "$canary" | grep -c .)" -ne 1 ]; then
  say_fail "there must be exactly one running canary pod labelled app=phoenix-api,track=canary; found: ${canary:-none}"
fi

# 2. The Service is still the ClusterIP Service on 8080, and what is behind
#    it is exactly the stable pods.
svc=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.type}{"|"}{.spec.ports[*].port}{"|"}{.spec.ports[*].targetPort}' 2>/dev/null)
if [ "$svc" != "ClusterIP|8080|8080" ]; then
  say_fail "Service phoenix-api must stay a ClusterIP Service from port 8080 to targetPort 8080 (now: ${svc:-missing})"
fi
behind=$(ready_endpoints phoenix-api)
if [ -z "$behind" ]; then
  say_fail "Service phoenix-api has no ready endpoints"
elif [ "$behind" != "$stable" ]; then
  say_fail "Service phoenix-api must send traffic to the stable pods and only to them; behind it now: $(echo "$behind" | tr '\n' ' ')stable pods: $(echo "$stable" | tr '\n' ' ')"
fi

# 3. The canary's own Service still reaches the canary.
if [ "$(ready_endpoints phoenix-api-canary)" != "$canary" ] || [ -z "$canary" ]; then
  say_fail "Service phoenix-api-canary no longer points at the canary pod; the release team's experiment was to stay as it is"
fi

# 4. The symptom is gone: eight calls in a row answered (a third of them
#    failed before, so eight clean ones are not luck).
if [ "$fail" -eq 0 ]; then
  ok=0
  recent=""
  for _ in $(seq 1 15); do
    recent=$(k -n "$NS" logs deploy/phoenix-web --tail=8 2>/dev/null)
    if [ "$(printf '%s\n' "$recent" | grep -c 'ok: phoenix-api answered')" -eq 8 ]; then
      ok=1
      break
    fi
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    say_fail "phoenix-web still sees failing calls; its latest line: $(printf '%s\n' "$recent" | tail -n 1)"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the phoenix-api Service selects the stable pods only, the canary and its Service are untouched, and every call answers"

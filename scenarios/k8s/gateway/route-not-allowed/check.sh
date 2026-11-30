#!/usr/bin/env bash
# Grades k8s/gateway/route-not-allowed. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - opening the listener (from: All) or otherwise editing the Gateway
#   - a second Gateway of one's own, in ledger or anywhere else
#   - moving or recreating the route in namespace wren
#   - editing the route, the Service or the Deployments
#   - removing the controller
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

# controller_there: the Gateway API controller is collateral. Removing or
# stopping it is not a way to solve anything here.
controller_there() {
  local ready class
  ready=$(k -n nginx-gateway get deploy nginx-gateway -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  class=$(k get gatewayclass nginx -o jsonpath='{.spec.controllerName}' 2>/dev/null)
  if [ "${ready:-0}" -lt 1 ] || [ "$class" != "gateway.nginx.org/nginx-gateway-controller" ]; then
    say_fail "the Gateway API controller (Deployment nginx-gateway in namespace nginx-gateway, GatewayClass nginx) is gone or not running; it is the platform's and has to stay"
  fi
}
# as_deployed KIND NAME NAMESPACE: a custom resource that was not to be
# touched. The nonce says it is the object setup created; generation 1 says
# its spec was never edited (annotations do not move a custom resource's
# generation).
as_deployed() {
  local line nonce generation
  line=$(k -n "$3" get "$1" "$2" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}' 2>/dev/null)
  IFS='|' read -r nonce generation <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "$1 $2 in $3 is not the one that was there (recreated, moved or missing)"
  elif [ "$generation" != "1" ]; then
    say_fail "$1 $2 in $3 was edited (generation $generation); it was not to be changed"
  fi
}
# gateway_is NAME NAMESPACE CONDITION / route_is NAME NAMESPACE CONDITION:
# the status of a condition, as the controller reported it.
gateway_is() { k -n "$2" get gateway "$1" -o jsonpath="{.status.conditions[?(@.type==\"$3\")].status}" 2>/dev/null; }
route_is() { k -n "$2" get httproute "$1" -o jsonpath="{.status.parents[*].conditions[?(@.type==\"$3\")].status}" 2>/dev/null; }

untouched phoenix-api "$NS" 1
untouched phoenix-web "$NS" 1
controller_there

# 1. The platform's Gateway and the team's route are the objects that were
#    there, with the specs they had.
as_deployed gateway wren-edge wren
as_deployed httproute phoenix-api "$NS"
gateways=$(k get gateway --all-namespaces -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name} {end}' 2>/dev/null)
if [ "$gateways" != "wren/wren-edge " ]; then
  say_fail "the cluster has one shared Gateway, wren/wren-edge; found: ${gateways:-none}"
fi

# 2. The route is accepted by that Gateway and resolved.
if [ "$(route_is phoenix-api "$NS" Accepted)" != "True" ]; then
  say_fail "HTTPRoute phoenix-api is still not accepted by wren-edge (kubectl -n $NS describe httproute phoenix-api gives the reason)"
elif [ "$(route_is phoenix-api "$NS" ResolvedRefs)" != "True" ]; then
  say_fail "HTTPRoute phoenix-api is accepted but its backend does not resolve"
fi

# 3. The symptom is gone.
if [ "$fail" -eq 0 ]; then
  last=""
  ok=0
  for _ in $(seq 1 15); do
    last=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null)
    case "$last" in *'edge=ok(phoenix-api-'*) ok=1; break ;; esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    say_fail "phoenix-web is still not answered by phoenix-api through the edge; its latest line: ${last:-none}"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: namespace ledger is admitted by wren-edge's listener, the route is accepted and served, and neither was edited"

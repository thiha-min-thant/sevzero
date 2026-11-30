#!/usr/bin/env bash
# Grades k8s/gateway/expose-the-api. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - an HTTPRoute without the hostname (every host reaches phoenix-api)
#   - a Service named phoenix-edge-nginx made by hand instead of a Gateway
#   - a Gateway of another class, or one the controller has not programmed
#   - changing the phoenix-api Service or the workloads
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
svc=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$svc" != 'ClusterIP|{"app":"phoenix-api"}|8080' ]; then
  say_fail "Service phoenix-api was changed (now: ${svc:-missing}); the edge sits in front of it as it is"
fi

# 1. The Gateway that was asked for, programmed by the controller.
line=$(k -n "$NS" get gateway phoenix-edge -o jsonpath='{.spec.gatewayClassName}{"|"}{range .spec.listeners[*]}{.name}/{.protocol}/{.port},{end}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no Gateway phoenix-edge in $NS"
else
  case "$line" in
    'nginx|http/HTTP/80,') ;;
    'nginx|'*) say_fail "Gateway phoenix-edge must have exactly one listener, named http, HTTP on port 80 (now: ${line#nginx|})" ;;
    *) say_fail "Gateway phoenix-edge is of class '${line%%|*}'; the platform offers nginx" ;;
  esac
  if [ "$(gateway_is phoenix-edge "$NS" Programmed)" != "True" ]; then
    say_fail "Gateway phoenix-edge is not Programmed yet (kubectl -n $NS describe gateway phoenix-edge); a new Gateway takes a few seconds"
  fi
fi

# 2. The route, attached to it and resolved.
line=$(k -n "$NS" get httproute phoenix-api -o jsonpath='{.spec.parentRefs[*].name}{"|"}{.spec.hostnames}{"|"}{range .spec.rules[*]}{range .backendRefs[*]}{.name}:{.port},{end}{end}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no HTTPRoute phoenix-api in $NS"
else
  IFS='|' read -r parents hostnames backends <<EOT
$line
EOT
  if [ "$parents" != "phoenix-edge" ]; then
    say_fail "HTTPRoute phoenix-api must be attached to Gateway phoenix-edge and only to it (parentRefs: ${parents:-none})"
  fi
  if [ "$hostnames" != '["api.ledger.internal"]' ]; then
    say_fail "HTTPRoute phoenix-api must list the hostname api.ledger.internal and no other (hostnames: ${hostnames:-none, which means every host})"
  fi
  if [ "$backends" != "phoenix-api:8080," ]; then
    say_fail "HTTPRoute phoenix-api must send to Service phoenix-api on port 8080 (backendRefs: ${backends:-none})"
  fi
  if [ "$(route_is phoenix-api "$NS" Accepted)" != "True" ] || [ "$(route_is phoenix-api "$NS" ResolvedRefs)" != "True" ]; then
    say_fail "the controller has not accepted or resolved HTTPRoute phoenix-api (kubectl -n $NS describe httproute phoenix-api)"
  fi
fi

# 3. It behaves: the named host gets phoenix-api, any other host gets 404.
if [ "$fail" -eq 0 ]; then
  last=""
  ok=0
  for _ in $(seq 1 15); do
    last=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null)
    case "$last" in
      *'api=ok(phoenix-api-'*') other=404') ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    say_fail "through the edge, api.ledger.internal must be answered by a phoenix-api pod and other.ledger.internal by 404; phoenix-web's latest line: ${last:-none}"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: Gateway phoenix-edge is programmed and HTTPRoute phoenix-api serves api.ledger.internal from phoenix-api, and nothing else"

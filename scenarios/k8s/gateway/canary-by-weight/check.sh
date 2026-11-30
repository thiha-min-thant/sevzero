#!/usr/bin/env bash
# Grades k8s/gateway/canary-by-weight. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - a second route for the canary instead of rules in the one route
#   - weights in another proportion, or the split also applied to the header
#   - the header rule sending to both Services
#   - shifting traffic by scaling, relabelling or editing a Service selector
#   - recreating the route; editing the Gateway; removing the controller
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

untouched phoenix-api "$NS" 2
untouched phoenix-api-canary "$NS" 1
untouched phoenix-web "$NS" 1
untouched phoenix-qa "$NS" 1
controller_there
as_deployed gateway phoenix-edge "$NS"
for s in phoenix-api phoenix-api-canary; do
  sel=$(k -n "$NS" get svc "$s" -o jsonpath='{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
  if [ "$sel" != "{\"app\":\"$s\"}|8080" ]; then
    say_fail "Service $s was changed (now: ${sel:-missing}); the split is the route's job"
  fi
done

# 1. One route, the same object, same host, same Gateway.
routes=$(k -n "$NS" get httproute -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)
if [ "$routes" != "phoenix-api" ]; then
  say_fail "namespace $NS must have the one HTTPRoute phoenix-api; found: ${routes:-none}"
fi
line=$(k -n "$NS" get httproute phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.parentRefs[*].name}{"|"}{.spec.hostnames}' 2>/dev/null)
IFS='|' read -r nonce parents hostnames <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "HTTPRoute phoenix-api is not the one that was there (recreated or missing); edit it in place"
fi
if [ "$parents" != "phoenix-edge" ] || [ "$hostnames" != '["api.ledger.internal"]' ]; then
  say_fail "HTTPRoute phoenix-api must stay on Gateway phoenix-edge with the host api.ledger.internal (parentRefs: ${parents:-none}, hostnames: ${hostnames:-none})"
fi

# 2. Its rules: one for the header with the canary alone, one without a
#    header that splits nine to one. Printed as "headers|backends" per rule.
rules=$(k -n "$NS" get httproute phoenix-api -o jsonpath='{range .spec.rules[*]}{range .matches[*]}{range .headers[*]}{.name}={.value},{end}{end}|{range .backendRefs[*]}{.name}:{.weight},{end}{"\n"}{end}' 2>/dev/null)
header_rule=0
split_rule=0
while IFS='|' read -r headers backends; do
  [ -n "$headers$backends" ] || continue
  refs=$(printf '%s' "$backends" | tr -cd ',' | wc -c)
  stable=$(printf '%s' "$backends" | tr ',' '\n' | sed -n 's/^phoenix-api:\([0-9][0-9]*\)$/\1/p')
  canary=$(printf '%s' "$backends" | tr ',' '\n' | sed -n 's/^phoenix-api-canary:\([0-9][0-9]*\)$/\1/p')
  case "$(printf '%s' "$headers" | tr '[:upper:]' '[:lower:]')" in
    'x-release=canary,')
      if [ "$refs" -eq 1 ] && [ -n "$canary" ] && [ "$canary" -gt 0 ]; then header_rule=1; fi ;;
    '')
      if [ "$refs" -eq 2 ] && [ -n "$stable" ] && [ -n "$canary" ] && [ "$canary" -gt 0 ] && [ "$stable" -eq $(( canary * 9 )) ]; then split_rule=1; fi ;;
  esac
done <<EOT
$rules
EOT
if [ "$header_rule" -ne 1 ]; then
  say_fail "no rule sends requests with the header x-release: canary to phoenix-api-canary alone (rules as headers|backends: $(echo "$rules" | tr '\n' ' '))"
fi
if [ "$split_rule" -ne 1 ]; then
  say_fail "no rule without a header match splits phoenix-api and phoenix-api-canary nine to one, for example weights 90 and 10 (rules as headers|backends: $(echo "$rules" | tr '\n' ' '))"
fi
if [ "$(route_is phoenix-api "$NS" Accepted)" != "True" ] || [ "$(route_is phoenix-api "$NS" ResolvedRefs)" != "True" ]; then
  say_fail "the controller has not accepted or resolved HTTPRoute phoenix-api (kubectl -n $NS describe httproute phoenix-api)"
fi

# 3. It behaves: with the header, always the canary; without it, mostly the
#    stable pods and now and then the canary.
if [ "$fail" -eq 0 ]; then
  ok=0
  for _ in $(seq 1 15); do
    qa=$(k -n "$NS" logs deploy/phoenix-qa --tail=8 2>/dev/null)
    if [ "$(printf '%s\n' "$qa" | grep -c 'edge=ok(phoenix-api-canary-')" -eq 8 ]; then
      ok=1
      break
    fi
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    say_fail "phoenix-qa, which sends x-release: canary, is not always answered by the canary; its latest line: $(printf '%s\n' "$qa" | tail -n 1)"
  fi
  web=$(k -n "$NS" logs deploy/phoenix-web --tail=60 2>/dev/null)
  to_canary=$(printf '%s\n' "$web" | grep -c 'edge=ok(phoenix-api-canary-')
  failed=$(printf '%s\n' "$web" | tail -n 10 | grep -c 'edge=fail')
  if [ "$failed" -gt 0 ]; then
    say_fail "calls from phoenix-web through the edge are failing: $(printf '%s\n' "$web" | tail -n 1)"
  elif [ "$to_canary" -eq 0 ]; then
    say_fail "none of phoenix-web's last 60 calls reached the canary; at one in ten that is rare, so give it a minute and check again"
  elif [ "$to_canary" -gt 24 ]; then
    say_fail "$to_canary of phoenix-web's last 60 calls reached the canary; one in ten was asked for"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the route sends x-release: canary to the canary and splits everything else nine to one; nothing but the route was changed"

#!/usr/bin/env bash
# Grades k8s/gateway/moved-and-marked. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - a request header instead of a response header
#   - a redirect with status 302, or to another path, or a rewrite that
#     still sends /reports to phoenix-api
#   - a second HTTPRoute for the redirect, or the route recreated
#   - changing the Gateway, the backend or the controller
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
# route_is NAME NAMESPACE CONDITION: the status of a condition, as the
# controller reported it.
route_is() { k -n "$2" get httproute "$1" -o jsonpath="{.status.parents[*].conditions[?(@.type==\"$3\")].status}" 2>/dev/null; }

untouched phoenix-api "$NS" 1
untouched phoenix-web "$NS" 1
controller_there
line=$(k -n "$NS" get gateway phoenix-edge -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}' 2>/dev/null)
if [ "$line" != "$SEV_NONCE|1" ]; then
  say_fail "Gateway phoenix-edge was changed or recreated; only the route changes"
fi
svc=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$svc" != 'ClusterIP|{"app":"phoenix-api"}|8080' ]; then
  say_fail "Service phoenix-api was changed (now: ${svc:-missing}); the edge sits in front of it as it is"
fi

# 1. The route: the deployed object, still the only one, on the same
#    Gateway and host, accepted by the controller.
routes=$(k -n "$NS" get httproute -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' 2>/dev/null)
line=$(k -n "$NS" get httproute phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.parentRefs[*].name}{"|"}{.spec.hostnames}' 2>/dev/null)
IFS='|' read -r nonce parents hostnames <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "HTTPRoute phoenix-api is not the one that was deployed (recreated or missing); edit it in place"
else
  if [ "${routes% }" != "phoenix-api" ]; then
    say_fail "the brief asks to edit the one HTTPRoute, phoenix-api; $NS now has: ${routes% }"
  fi
  if [ "$parents" != "phoenix-edge" ] || [ "$hostnames" != '["edge.ledger.internal"]' ]; then
    say_fail "HTTPRoute phoenix-api's Gateway or host was changed (parentRefs $parents, hostnames $hostnames); only its rules change"
  fi
  if [ "$(route_is phoenix-api "$NS" Accepted)" != "True" ] || [ "$(route_is phoenix-api "$NS" ResolvedRefs)" != "True" ]; then
    say_fail "the controller has not accepted or resolved HTTPRoute phoenix-api (kubectl -n $NS describe httproute phoenix-api says why)"
  fi
fi

# 2. It behaves. The caller's line is the verdict; the controller needs a
#    few seconds after a change.
if [ "$fail" -eq 0 ]; then
  last=""
  ok=0
  for _ in $(seq 1 15); do
    last=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null)
    case "$last" in
      *' api=ok(phoenix-api-'*') marked=phoenix-edge reports=301>http://reports.ledger.internal/reports/q3') ok=1; break ;;
      *' api=ok(phoenix-api-'*') marked=phoenix-edge reports=301>http://reports.ledger.internal:80/reports/q3') ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    case "$last" in
      *' api=ok(phoenix-api-'*) ;;
      *) say_fail "GET /hostname through the edge is no longer answered by a phoenix-api pod" ;;
    esac
    case "$last" in
      *' marked=phoenix-edge '*) ;;
      *) say_fail "the response to GET /hostname does not carry the header X-Ledger-Edge: phoenix-edge (a response header, set on the rule that has the backend)" ;;
    esac
    case "$last" in
      *' reports=301>http://reports.ledger.internal/reports/q3'|*' reports=301>http://reports.ledger.internal:80/reports/q3') ;;
      *) say_fail "GET /reports/q3 is not answered with a 301 to http://reports.ledger.internal/reports/q3 (the same path on the new host)" ;;
    esac
    echo "       phoenix-web's latest line: ${last:-none}"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: responses from phoenix-api carry the edge's header, and /reports is redirected with 301 to the same path on reports.ledger.internal"

#!/usr/bin/env bash
# Grades k8s/gateway/match-and-mirror. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - header and query conditions AND-ed in a single match entry instead of
#     OR-ed across separate match entries or rules
#   - matching any X-Ledger-Channel value or any preview value (checked by
#     hdr_other and qry_other)
#   - phoenix-shadow added to backendRefs instead of a RequestMirror filter
#   - mirroring a fraction instead of all default traffic, or mirroring
#     phoenix-beta traffic too
#   - a second HTTPRoute, or the route recreated instead of edited in place
#   - changing the Gateway, Deployments, Services or controller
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
untouched phoenix-beta "$NS" 1
untouched phoenix-shadow "$NS" 1
untouched phoenix-web "$NS" 1
controller_there
line=$(k -n "$NS" get gateway phoenix-edge -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}' 2>/dev/null)
if [ "$line" != "$SEV_NONCE|1" ]; then
  say_fail "Gateway phoenix-edge was changed or recreated; only the route changes"
fi
for s in phoenix-api phoenix-beta phoenix-shadow; do
  svc=$(k -n "$NS" get svc "$s" -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
  if [ "$svc" != "ClusterIP|{\"app\":\"$s\"}|8080" ]; then
    say_fail "Service $s was changed (now: ${svc:-missing}); the edge sits in front of it as it is"
  fi
done

# 1. The route: edited in place, still the only one, accepted by the
#    controller, mirroring default traffic to phoenix-shadow via a filter.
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

  rules=$(k -n "$NS" get httproute phoenix-api -o jsonpath='{range .spec.rules[*]}{range .backendRefs[*]}{.name}:{.port},{end}|{range .filters[*]}{.type}:{.requestMirror.backendRef.name}:{.requestMirror.backendRef.port}:{.requestMirror.percent}:{.requestMirror.fraction.numerator},{end}{"\n"}{end}' 2>/dev/null)
  has_api_mirror=0
  partial_mirror=0
  beta_mirror=0
  shadow_backend=0
  while IFS='|' read -r backends filters; do
    [ -n "$backends$filters" ] || continue
    case ",$backends" in
      *,phoenix-shadow:*) shadow_backend=1 ;;
    esac
    case ",$backends" in
      *,phoenix-api:8080,*)
        case ",$filters" in
          *,RequestMirror:phoenix-shadow:8080::,*|*,RequestMirror:phoenix-shadow:8080:100:,*) has_api_mirror=1 ;;
          *,RequestMirror:phoenix-shadow:8080:*) partial_mirror=1 ;;
        esac
        ;;
    esac
    case ",$backends" in
      *,phoenix-beta:*)
        case ",$filters" in
          *,RequestMirror:*) beta_mirror=1 ;;
        esac
        ;;
    esac
  done <<EOT
$rules
EOT
  if [ "$shadow_backend" -eq 1 ]; then
    say_fail "phoenix-shadow is listed in backendRefs; mirroring must use a RequestMirror filter so its response is never returned to the caller"
  fi
  if [ "$partial_mirror" -eq 1 ] && [ "$has_api_mirror" -eq 0 ]; then
    say_fail "the RequestMirror filter on the phoenix-api rule mirrors only a fraction; every default request must be mirrored to phoenix-shadow"
  elif [ "$has_api_mirror" -eq 0 ]; then
    say_fail "the rule routing to phoenix-api has no RequestMirror filter targeting phoenix-shadow on port 8080"
  fi
  if [ "$beta_mirror" -eq 1 ]; then
    say_fail "a rule routing to phoenix-beta also has a RequestMirror filter; only default requests routed to phoenix-api should be mirrored"
  fi
fi

# 2. It behaves: all five probes land on the right backend, and phoenix-shadow
#    actually receives mirrored GET /hostname traffic.
if [ "$fail" -eq 0 ]; then
  last=""
  ok=0
  for _ in $(seq 1 15); do
    last=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null)
    case "$last" in
      *' base=ok(phoenix-api-'*') hdr=ok(phoenix-beta-'*') hdr_other=ok(phoenix-api-'*') qry=ok(phoenix-beta-'*') qry_other=ok(phoenix-api-'*')') ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    case "$last" in
      *' base=ok(phoenix-api-'*) ;;
      *) say_fail "plain GET /hostname through the edge is not answered by a phoenix-api pod" ;;
    esac
    case "$last" in
      *' hdr=ok(phoenix-beta-'*) ;;
      *) say_fail "GET /hostname with header X-Ledger-Channel: beta is not routed to phoenix-beta (note: conditions inside one match entry are AND-ed; use separate match entries or rules for header and query)" ;;
    esac
    case "$last" in
      *' hdr_other=ok(phoenix-api-'*) ;;
      *) say_fail "GET /hostname with header X-Ledger-Channel: alpha must stay on phoenix-api (match the exact value beta)" ;;
    esac
    case "$last" in
      *' qry=ok(phoenix-beta-'*) ;;
      *) say_fail "GET /hostname?preview=true is not routed to phoenix-beta" ;;
    esac
    case "$last" in
      *' qry_other=ok(phoenix-api-'*) ;;
      *) say_fail "GET /hostname?preview=false must stay on phoenix-api (match the exact value true)" ;;
    esac
    echo "       phoenix-web's latest line: ${last:-none}"
  fi

  mirrored=0
  for _ in $(seq 1 5); do
    if k -n "$NS" logs deploy/phoenix-shadow --since=15s 2>/dev/null | grep 'GET /hostname$' >/dev/null; then
      mirrored=1
      break
    fi
    sleep 3
  done
  if [ "$mirrored" -ne 1 ]; then
    say_fail "phoenix-shadow has not received any mirrored GET /hostname requests in the last 15 seconds (check the RequestMirror filter and controller status)"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: X-Ledger-Channel: beta and ?preview=true route to phoenix-beta, all other requests stay on phoenix-api and mirror to phoenix-shadow"

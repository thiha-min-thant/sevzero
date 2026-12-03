#!/usr/bin/env bash
# Grades k8s/gateway/ingress-to-gateway. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - using PathPrefix instead of Exact on /archive/status (subpath answers 200)
#   - using Exact instead of PathPrefix on /api (/api/items answers 404)
#   - omitting hostname restriction (other.ledger.internal reaches a backend)
#   - adding a catch-all / rule (other_path answers 200)
#   - creating a plain HTTP listener or an extra listener on phoenix-edge
#   - creating two HTTPRoutes instead of one, or a second Gateway
#   - deleting or editing the legacy Ingress phoenix-legacy
#   - modifying the TLS Secret, the Deployments, the Services or the controller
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

# gateway_is NAME NAMESPACE CONDITION / route_is NAME NAMESPACE CONDITION:
# the status of a condition, as the controller reported it.
gateway_is() { k -n "$2" get gateway "$1" -o jsonpath="{.status.conditions[?(@.type==\"$3\")].status}" 2>/dev/null; }
route_is() { k -n "$2" get httproute "$1" -o jsonpath="{.status.parents[*].conditions[?(@.type==\"$3\")].status}" 2>/dev/null; }

# 1. Collateral: workloads, Services, TLS Secret, legacy Ingress, controller.
untouched phoenix-api "$NS" 1
untouched phoenix-archive "$NS" 1
untouched phoenix-web "$NS" 1
controller_there
for s in phoenix-api phoenix-archive; do
  svc=$(k -n "$NS" get svc "$s" -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
  if [ "$svc" != "ClusterIP|{\"app\":\"$s\"}|8080" ]; then
    say_fail "Service $s was changed (now: ${svc:-missing}); the edge sits in front of it as it is"
  fi
done
secret=$(k -n "$NS" get secret app-ledger-internal-tls -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.type}' 2>/dev/null)
if [ "$secret" != "$SEV_NONCE|kubernetes.io/tls" ]; then
  say_fail "Secret app-ledger-internal-tls in $NS is not the one the PKI team issued (recreated, retyped or missing)"
fi
ing=$(k -n "$NS" get ingresses phoenix-legacy -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}' 2>/dev/null)
IFS='|' read -r ing_nonce ing_gen <<EOT
$ing
EOT
if [ "$ing_nonce" != "$SEV_NONCE" ]; then
  say_fail "Ingress phoenix-legacy in $NS is not the one that was there (deleted or recreated); keep it untouched until cutover completes"
elif [ "$ing_gen" != "1" ]; then
  say_fail "Ingress phoenix-legacy in $NS was edited (generation ${ing_gen:-unset}); keep it untouched until cutover completes"
fi

# 2. The Gateway: one Gateway phoenix-edge of class nginx with one HTTPS
#    listener for app.ledger.internal using app-ledger-internal-tls.
gateways=$(k -n "$NS" get gateway -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' 2>/dev/null)
gw_class=$(k -n "$NS" get gateway phoenix-edge -o jsonpath='{.spec.gatewayClassName}' 2>/dev/null)
if [ -z "$gw_class" ]; then
  say_fail "there is no Gateway phoenix-edge in $NS"
else
  if [ "${gateways% }" != "phoenix-edge" ]; then
    say_fail "namespace $NS must have only Gateway phoenix-edge; found: ${gateways% }"
  fi
  if [ "$gw_class" != "nginx" ]; then
    say_fail "Gateway phoenix-edge is of class '$gw_class'; the platform offers nginx"
  fi
  listeners=$(k -n "$NS" get gateway phoenix-edge -o jsonpath='{range .spec.listeners[*]}{.name}|{.port}|{.protocol}|{.hostname}|{.tls.mode}|{.tls.certificateRefs[*].name}{"\n"}{end}' 2>/dev/null)
  if [ "$listeners" != "https|443|HTTPS|app.ledger.internal|Terminate|app-ledger-internal-tls" ]; then
    shown=$(printf '%s' "$listeners" | tr '\n' ',')
    say_fail "Gateway phoenix-edge must have exactly one listener named https: HTTPS on port 443 for app.ledger.internal terminating with Secret app-ledger-internal-tls (now: ${shown:-none})"
  fi
  if [ "$(gateway_is phoenix-edge "$NS" Programmed)" != "True" ]; then
    say_fail "Gateway phoenix-edge is not Programmed yet (kubectl -n $NS describe gateway phoenix-edge); a new Gateway takes a few seconds"
  fi
fi

# 3. One HTTPRoute named phoenix-app attached to phoenix-edge for
#    app.ledger.internal, accepted and resolved by the controller.
routes=$(k -n "$NS" get httproute -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' 2>/dev/null)
line=$(k -n "$NS" get httproute phoenix-app -o jsonpath='{.spec.parentRefs[*].name}{"|"}{.spec.hostnames}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no HTTPRoute phoenix-app in $NS"
else
  if [ "${routes% }" != "phoenix-app" ]; then
    say_fail "the brief asks for one HTTPRoute, phoenix-app; $NS has: ${routes% }"
  fi
  if [ "${line%%|*}" != "phoenix-edge" ]; then
    say_fail "HTTPRoute phoenix-app must be attached to Gateway phoenix-edge and only to it (parentRefs: ${line%%|*})"
  fi
  if [ "${line##*|}" != '["app.ledger.internal"]' ]; then
    say_fail "HTTPRoute phoenix-app must list hostname app.ledger.internal and no other (hostnames: ${line##*|})"
  fi
  if [ "$(route_is phoenix-app "$NS" Accepted)" != "True" ] || [ "$(route_is phoenix-app "$NS" ResolvedRefs)" != "True" ]; then
    say_fail "the controller has not accepted or resolved HTTPRoute phoenix-app (kubectl -n $NS describe httproute phoenix-app)"
  fi
fi

# 4. Live behaviour through the new Gateway and HTTPRoute: every path rule
#    from phoenix-legacy matches with the right path type and backend, TLS
#    verifies against the CA, and unknown paths and hosts do not reach a
#    backend.
if [ "$fail" -eq 0 ]; then
  last=""
  ok=0
  for _ in $(seq 1 15); do
    last=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null)
    case "$last" in
      *' api=ok(phoenix-api-'*') api_sub=ok(phoenix-api-'*') archive=ok(phoenix-archive-'*') archive_sub=404 other_path=404 other_host=404'|\
      *' api=ok(phoenix-api-'*') api_sub=ok(phoenix-api-'*') archive=ok(phoenix-archive-'*') archive_sub=404 other_path=404 other_host=000')
        ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    case "$last" in
      *' api=fail('*)
        say_fail "phoenix-web cannot complete a verified HTTPS request to /api on app.ledger.internal (if the Gateway was just created, CoreDNS may cache the missing Service name for up to 30 seconds)" ;;
      *' api=ok(phoenix-api-'*') '*) ;;
      *) say_fail "GET /api on app.ledger.internal through phoenix-edge is not answered by a phoenix-api pod" ;;
    esac
    case "$last" in
      *' api_sub=ok(phoenix-api-'*') '*) ;;
      *) say_fail "GET /api/items on app.ledger.internal is not answered by a phoenix-api pod: /api must use PathPrefix matching, not Exact" ;;
    esac
    case "$last" in
      *' archive=ok(phoenix-archive-'*') '*) ;;
      *) say_fail "GET /archive/status on app.ledger.internal is not answered by a phoenix-archive pod" ;;
    esac
    case "$last" in
      *' archive_sub=404 '*) ;;
      *) say_fail "GET /archive/status/extra was not turned away with 404: /archive/status must use Exact matching, not PathPrefix" ;;
    esac
    case "$last" in
      *' other_path=404 '*) ;;
      *) say_fail "GET / on app.ledger.internal was answered; only the paths from phoenix-legacy may reach a backend" ;;
    esac
    case "$last" in
      *' other_host=404'|*' other_host=000') ;;
      *) say_fail "requests for other.ledger.internal reached a backend; only app.ledger.internal may be served" ;;
    esac
    echo "       phoenix-web's latest line: ${last:-none}"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: Gateway phoenix-edge and HTTPRoute phoenix-app reproduce phoenix-legacy's TLS, host and path rules (Prefix and Exact) while leaving phoenix-legacy intact"

#!/usr/bin/env bash
# Grades k8s/gateway/https-listener. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes. The proof
# is the caller's: it verifies the certificate against the CA and the host.
#
# Rejects (reviewers can try them):
#   - a second Gateway for HTTPS instead of a listener on phoenix-edge
#   - replacing the http listener with the https one (port 80 must still work)
#   - an HTTPS listener without the hostname, or with another certificate
#   - editing the route or the Secret; recreating the Gateway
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
as_deployed httproute phoenix-api "$NS"
secret=$(k -n "$NS" get secret api-ledger-internal-tls -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.type}' 2>/dev/null)
if [ "$secret" != "$SEV_NONCE|kubernetes.io/tls" ]; then
  say_fail "Secret api-ledger-internal-tls is not the one the PKI team issued (recreated, retyped or missing)"
fi

# 1. One Gateway, the same object, with both listeners.
gateways=$(k get gateway --all-namespaces -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name} {end}' 2>/dev/null)
if [ "$gateways" != "$NS/phoenix-edge " ]; then
  say_fail "the listener belongs on the one Gateway $NS/phoenix-edge; found: ${gateways:-none}"
fi
line=$(k -n "$NS" get gateway phoenix-edge -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.gatewayClassName}' 2>/dev/null)
if [ "$line" != "$SEV_NONCE|nginx" ]; then
  say_fail "Gateway phoenix-edge is not the one that was there (recreated or missing); add the listener in place"
fi
listeners=$(k -n "$NS" get gateway phoenix-edge -o jsonpath='{range .spec.listeners[*]}{.name}|{.port}|{.protocol}|{.hostname}|{.tls.mode}|{.tls.certificateRefs[*].name}{"\n"}{end}' 2>/dev/null)
if ! printf '%s\n' "$listeners" | grep '^http|80|HTTP|' >/dev/null; then
  say_fail "the listener http (HTTP, port 80) is gone from phoenix-edge; plain HTTP has to keep working"
fi
https=$(printf '%s\n' "$listeners" | grep '^https|')
case "$https" in
  'https|443|HTTPS|api.ledger.internal|Terminate|api-ledger-internal-tls') ;;
  '') say_fail "Gateway phoenix-edge has no listener named https" ;;
  *) say_fail "listener https must be HTTPS on 443 for api.ledger.internal, terminating with Secret api-ledger-internal-tls (now, as name|port|protocol|hostname|mode|secret: $https)" ;;
esac
if [ "$(gateway_is phoenix-edge "$NS" Programmed)" != "True" ]; then
  say_fail "Gateway phoenix-edge is not Programmed (kubectl -n $NS describe gateway phoenix-edge shows each listener's conditions)"
fi

# 2. It behaves: the verified HTTPS call and the plain one both answer.
if [ "$fail" -eq 0 ]; then
  last=""
  ok=0
  for _ in $(seq 1 15); do
    last=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null)
    case "$last" in
      *'https=ok(phoenix-api-'*') http=ok') ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    say_fail "phoenix-web must be answered by phoenix-api on https (certificate verified) and on http; its latest line: ${last:-none}"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-edge terminates TLS for api.ledger.internal on 443 with the issued certificate, the route is served on both listeners"

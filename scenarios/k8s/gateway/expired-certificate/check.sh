#!/usr/bin/env bash
# Grades k8s/gateway/expired-certificate. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - editing Gateway phoenix-edge to point at api-ledger-internal-tls-next
#     instead of rotating api-ledger-internal-tls
#   - deleting or replacing ConfigMap ledger-edge-ca with a self-signed CA
#   - deleting or replacing Secret api-ledger-internal-tls-next
#   - recreating api-ledger-internal-tls as Opaque instead of kubernetes.io/tls
#   - changing phoenix-web to skip certificate verification (-k)
#   - editing HTTPRoute phoenix-api, Service phoenix-api or the Deployments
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
gateway_is() { k -n "$2" get gateway "$1" -o jsonpath="{.status.conditions[?(@.type==\"$3\")].status}" 2>/dev/null; }

untouched phoenix-api "$NS" 1
untouched phoenix-web "$NS" 1
controller_there
as_deployed gateway phoenix-edge "$NS"
as_deployed httproute phoenix-api "$NS"

svc=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$svc" != 'ClusterIP|{"app":"phoenix-api"}|8080' ]; then
  say_fail "Service phoenix-api was changed (now: ${svc:-missing}); the edge sits in front of it as it is"
fi

# 1. The trust anchor and the staged renewal are both immutable and older
#    than the Gateway; replacing either is rejected.
gw_ts=$(k -n "$NS" get gateway phoenix-edge -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)

ca_line=$(k -n "$NS" get configmap ledger-edge-ca -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.immutable}{"|"}{.metadata.creationTimestamp}' 2>/dev/null)
IFS='|' read -r ca_nonce ca_imm ca_ts <<EOT
$ca_line
EOT
if [ "$ca_nonce" != "$SEV_NONCE" ] || [ "$ca_imm" != "true" ] || [ -z "$ca_ts" ] || { [ -n "$gw_ts" ] && [[ "$ca_ts" > "$gw_ts" ]]; }; then
  say_fail "ConfigMap ledger-edge-ca was changed, recreated or removed; it is the PKI team's CA and must stay untouched"
fi

next_line=$(k -n "$NS" get secret api-ledger-internal-tls-next -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.type}{"|"}{.immutable}{"|"}{.metadata.creationTimestamp}{"|"}{.data.tls\.crt}{"|"}{.data.tls\.key}' 2>/dev/null)
IFS='|' read -r next_nonce next_type next_imm next_ts next_crt next_key <<EOT
$next_line
EOT
if [ "$next_nonce" != "$SEV_NONCE" ] || [ "$next_type" != "kubernetes.io/tls" ] || [ "$next_imm" != "true" ] \
   || [ -z "$next_crt" ] || [ -z "$next_key" ] || { [ -n "$gw_ts" ] && [[ "$next_ts" > "$gw_ts" ]]; }; then
  say_fail "Secret api-ledger-internal-tls-next is not the PKI team's staged renewal (changed, recreated or missing); leave it intact"
fi

# 2. The active TLS Secret holds the renewed pair as kubernetes.io/tls.
cur_line=$(k -n "$NS" get secret api-ledger-internal-tls -o jsonpath='{.type}{"|"}{.data.tls\.crt}{"|"}{.data.tls\.key}' 2>/dev/null)
IFS='|' read -r cur_type cur_crt cur_key <<EOT
$cur_line
EOT
if [ -z "$cur_type" ]; then
  say_fail "Secret api-ledger-internal-tls is missing from namespace $NS"
elif [ "$cur_type" != "kubernetes.io/tls" ]; then
  say_fail "Secret api-ledger-internal-tls has type $cur_type; it must be kubernetes.io/tls"
elif [ -n "$next_crt" ] && { [ "$cur_crt" != "$next_crt" ] || [ "$cur_key" != "$next_key" ]; }; then
  say_fail "Secret api-ledger-internal-tls does not hold the renewed certificate and key from api-ledger-internal-tls-next"
fi

# 3. The Gateway still resolves its listener and is Programmed.
if [ "$fail" -eq 0 ]; then
  resolved=""
  for _ in $(seq 1 10); do
    resolved=$(k -n "$NS" get gateway phoenix-edge -o jsonpath='{.status.listeners[?(@.name=="https")].conditions[?(@.type=="ResolvedRefs")].status}' 2>/dev/null)
    if [ "$resolved" = "True" ] && [ "$(gateway_is phoenix-edge "$NS" Programmed)" = "True" ]; then break; fi
    sleep 3
  done
  if [ "$resolved" != "True" ] || [ "$(gateway_is phoenix-edge "$NS" Programmed)" != "True" ]; then
    say_fail "Gateway phoenix-edge is not Programmed with its https listener resolved (kubectl -n $NS describe gateway phoenix-edge says why)"
  fi
fi

# 4. The symptom is gone: verified HTTPS and plain HTTP both answer.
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
echo "PASS: api-ledger-internal-tls holds the renewed certificate, phoenix-edge serves valid TLS for api.ledger.internal on 443, and plain HTTP keeps working"

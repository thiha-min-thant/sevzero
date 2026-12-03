#!/usr/bin/env bash
# Grades k8s/gateway/backend-tls. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - switching phoenix-api to plain HTTP or editing/recreating Deployments
#   - using wellKnownCACertificates: System instead of ledger-backend-ca
#   - wrong validation.hostname or missing/wrong caCertificateRefs
#   - targeting another Service or adding extra BackendTLSPolicy objects
#   - editing Gateway phoenix-edge, HTTPRoute phoenix-api, or Service phoenix-api
#   - replacing immutable ConfigMap ledger-backend-ca or Secret phoenix-api-backend-tls
#   - removing or scaling down the Gateway API controller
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
untouched() {
  local name=$1 ns=$2 want=$3 line nonce generation replicas avail
  line=$(k -n "$ns" get deploy "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}{"|"}{.status.availableReplicas}' 2>/dev/null)
  IFS='|' read -r nonce generation replicas avail <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "Deployment $name in $ns is not the one that was deployed (recreated or missing); it was not to be touched"
  elif [ "$generation" != "2" ]; then
    say_fail "Deployment $name in $ns was edited after it was deployed (generation ${generation:-unset}); it was not to be changed"
  elif [ "$replicas" != "$want" ]; then
    say_fail "Deployment $name in $ns was scaled to ${replicas:-0} replicas; it runs $want"
  elif [ "${avail:-0}" != "$want" ]; then
    say_fail "Deployment $name in $ns has ${avail:-0} available replicas (expected $want)"
  fi
}
controller_there() {
  local ready class
  ready=$(k -n nginx-gateway get deploy nginx-gateway -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  class=$(k get gatewayclass nginx -o jsonpath='{.spec.controllerName}' 2>/dev/null)
  if [ "${ready:-0}" -lt 1 ] || [ "$class" != "gateway.nginx.org/nginx-gateway-controller" ]; then
    say_fail "the Gateway API controller (Deployment nginx-gateway in namespace nginx-gateway, GatewayClass nginx) is gone or not running; it is the platform's and has to stay"
  fi
}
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
route_is() { k -n "$2" get httproute "$1" -o jsonpath="{.status.parents[*].conditions[?(@.type==\"$3\")].status}" 2>/dev/null; }
policy_cond() {
  k -n "$NS" get backendtlspolicies "$1" \
    -o jsonpath="{.status.ancestors[?(@.ancestorRef.name==\"phoenix-edge\")].conditions[?(@.type==\"$2\")].status}" 2>/dev/null
}
last_two_ok() {
  local ns=$1 deploy=$2 lines line n=0
  lines=$(k -n "$ns" logs "deploy/$deploy" --tail=2 2>/dev/null || true)
  while IFS= read -r line; do
    case "$line" in
      *" api=ok(phoenix-api-"*")") n=$(( n + 1 )) ;;
    esac
  done <<EOT
$lines
EOT
  [ "$n" -eq 2 ]
}

# 1. Collateral: workloads, controller, Gateway, HTTPRoute, Service, CA and TLS Secret.
untouched phoenix-api "$NS" 1
untouched phoenix-web "$NS" 1
controller_there
as_deployed gateway phoenix-edge "$NS"
as_deployed httproute phoenix-api "$NS"

extra_gw=$(k -n "$NS" get gateways -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" && $0 != "phoenix-edge" { printf "%s ", $0 }')
if [ -n "$extra_gw" ]; then
  say_fail "unexpected extra Gateway(s) in $NS (${extra_gw% }); use phoenix-edge only"
fi
extra_route=$(k -n "$NS" get httproutes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" && $0 != "phoenix-api" { printf "%s ", $0 }')
if [ -n "$extra_route" ]; then
  say_fail "unexpected extra HTTPRoute(s) in $NS (${extra_route% }); use phoenix-api only"
fi

svc=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}/{.spec.ports[*].targetPort}' 2>/dev/null)
if [ "$svc" != "$SEV_NONCE"'|ClusterIP|{"app":"phoenix-api"}|8443/8443' ]; then
  say_fail "Service phoenix-api in $NS was changed or recreated (now: ${svc:-missing}); it was not to be touched"
fi

gw_ts=$(k -n "$NS" get gateway phoenix-edge -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)

ca_line=$(k -n "$NS" get configmap ledger-backend-ca -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.immutable}{"|"}{.metadata.creationTimestamp}' 2>/dev/null)
IFS='|' read -r ca_nonce ca_imm ca_ts <<EOT
$ca_line
EOT
ca_crt=$(k -n "$NS" get configmap ledger-backend-ca -o jsonpath='{.data.ca\.crt}' 2>/dev/null)
if [ "$ca_nonce" != "$SEV_NONCE" ] || [ "$ca_imm" != "true" ] || [ -z "$ca_crt" ] || [ -z "$ca_ts" ] \
   || { [ -n "$gw_ts" ] && [[ "$ca_ts" > "$gw_ts" ]]; }; then
  say_fail "ConfigMap ledger-backend-ca in $NS was changed, recreated or removed; it is the PKI team's CA and must stay untouched"
fi

sec_line=$(k -n "$NS" get secret phoenix-api-backend-tls -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.type}{"|"}{.immutable}{"|"}{.metadata.creationTimestamp}{"|"}{.data.tls\.crt}{"|"}{.data.tls\.key}' 2>/dev/null)
IFS='|' read -r sec_nonce sec_type sec_imm sec_ts sec_crt sec_key <<EOT
$sec_line
EOT
if [ "$sec_nonce" != "$SEV_NONCE" ] || [ "$sec_type" != "kubernetes.io/tls" ] || [ "$sec_imm" != "true" ] \
   || [ -z "$sec_crt" ] || [ -z "$sec_key" ] || [ -z "$sec_ts" ] \
   || { [ -n "$gw_ts" ] && [[ "$sec_ts" > "$gw_ts" ]]; }; then
  say_fail "Secret phoenix-api-backend-tls in $NS was changed, recreated or removed; leave the backend certificate intact"
fi

# 2. BackendTLSPolicy phoenix-api-tls: sole policy, exact targetRef, exact
#    hostname, and caCertificateRefs referencing ledger-backend-ca (not System).
policies=$(k -n "$NS" get backendtlspolicies -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -v '^$' || true)
policy_count=$(printf '%s\n' "$policies" | grep -c . || true)
if ! k -n "$NS" get backendtlspolicies phoenix-api-tls >/dev/null 2>&1; then
  say_fail "there is no BackendTLSPolicy named phoenix-api-tls in namespace $NS"
else
  if [ "$policy_count" -ne 1 ]; then
    say_fail "expected only BackendTLSPolicy phoenix-api-tls in $NS, found: $(printf '%s' "$policies" | tr '\n' ' ')"
  fi

  targets=$(k -n "$NS" get backendtlspolicies phoenix-api-tls -o jsonpath='{range .spec.targetRefs[*]}{.group}|{.kind}|{.name}|{.sectionName}{"\n"}{end}' 2>/dev/null | grep -v '^$' || true)
  t_count=$(printf '%s\n' "$targets" | grep -c . || true)
  case "$t_count|$targets" in
    '1||Service|phoenix-api|'|'1||Service|phoenix-api|https') ;;
    *) say_fail "BackendTLSPolicy phoenix-api-tls spec.targetRefs must target only core Service phoenix-api (optional sectionName https); found: ${targets:-none}" ;;
  esac

  val_line=$(k -n "$NS" get backendtlspolicies phoenix-api-tls -o jsonpath='{.spec.validation.hostname}{"|"}{.spec.validation.wellKnownCACertificates}' 2>/dev/null)
  IFS='|' read -r v_host v_wellknown <<EOT
$val_line
EOT
  if [ "$v_host" != "api-backend.ledger.internal" ]; then
    say_fail "BackendTLSPolicy phoenix-api-tls spec.validation.hostname must be api-backend.ledger.internal (found: ${v_host:-unset})"
  fi
  if [ -n "$v_wellknown" ]; then
    say_fail "BackendTLSPolicy phoenix-api-tls sets wellKnownCACertificates ($v_wellknown); trust the private CA ConfigMap ledger-backend-ca via caCertificateRefs instead"
  fi

  ca_refs=$(k -n "$NS" get backendtlspolicies phoenix-api-tls -o jsonpath='{range .spec.validation.caCertificateRefs[*]}{.group}|{.kind}|{.name}{"\n"}{end}' 2>/dev/null | grep -v '^$' || true)
  ca_ref_count=$(printf '%s\n' "$ca_refs" | grep -c . || true)
  if [ "$ca_ref_count" -ne 1 ] || [ "$ca_refs" != "|ConfigMap|ledger-backend-ca" ]; then
    say_fail "BackendTLSPolicy phoenix-api-tls spec.validation.caCertificateRefs must reference only core ConfigMap ledger-backend-ca (found: ${ca_refs:-none})"
  fi

  sans=$(k -n "$NS" get backendtlspolicies phoenix-api-tls -o jsonpath='{range .spec.validation.subjectAltNames[*]}{.type}|{.hostname}|{.uri}{"\n"}{end}' 2>/dev/null | grep -v '^$' || true)
  if [ -n "$sans" ] && [ "$sans" != "Hostname|api-backend.ledger.internal|" ]; then
    say_fail "BackendTLSPolicy phoenix-api-tls spec.validation.subjectAltNames must be empty or match only Hostname api-backend.ledger.internal (found: $sans)"
  fi
fi

# 3. Controller reconciliation status: policy Accepted & ResolvedRefs, Gateway
#    Programmed, HTTPRoute Accepted & ResolvedRefs.
if [ "$fail" -eq 0 ]; then
  pol_acc=""
  pol_res=""
  for _ in $(seq 1 10); do
    pol_acc=$(policy_cond phoenix-api-tls Accepted)
    pol_res=$(policy_cond phoenix-api-tls ResolvedRefs)
    if [ "$pol_acc" = "True" ] && [ "$pol_res" = "True" ]; then break; fi
    sleep 3
  done
  if [ "$pol_acc" != "True" ] || [ "$pol_res" != "True" ]; then
    say_fail "BackendTLSPolicy phoenix-api-tls is not Accepted and ResolvedRefs for Gateway phoenix-edge (Accepted=${pol_acc:-unset}, ResolvedRefs=${pol_res:-unset}; check kubectl -n $NS describe backendtlspolicy phoenix-api-tls)"
  fi
  if [ "$(gateway_is phoenix-edge "$NS" Programmed)" != "True" ]; then
    say_fail "Gateway phoenix-edge is not Programmed"
  fi
  if [ "$(route_is phoenix-api "$NS" Accepted)" != "True" ] || [ "$(route_is phoenix-api "$NS" ResolvedRefs)" != "True" ]; then
    say_fail "HTTPRoute phoenix-api is not Accepted with ResolvedRefs=True"
  fi
fi

# 4. Live end-to-end verification: phoenix-web receives HTTP 200 answers from
#    phoenix-api through the TLS-verified backend connection.
if [ "$fail" -eq 0 ]; then
  ok=0
  for _ in $(seq 1 15); do
    if last_two_ok "$NS" phoenix-web; then
      ok=1
      break
    fi
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    last=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)
    say_fail "phoenix-web is not receiving HTTP 200 answers from phoenix-api through phoenix-edge (latest log: ${last:-none})"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: BackendTLSPolicy phoenix-api-tls verifies phoenix-api against ledger-backend-ca for api-backend.ledger.internal, NGINX Gateway Fabric accepted and resolved it, and phoenix-web receives HTTP 200"

#!/usr/bin/env bash
# Grades k8s/networking/ingress-tls. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - omitting spec.tls (plain HTTP only; HTTPS fails verification)
#   - wrong host or wildcard host (*.ledger.internal) or omitted host
#   - missing or wrong spec.ingressClassName
#   - wrong path, wrong pathType (Exact instead of Prefix), extra rules/paths,
#     or a catch-all defaultBackend
#   - extra Ingress objects in ledger
#   - editing or recreating phoenix-web, phoenix-api, Service phoenix-api,
#     Secret api-ledger-internal-tls, ConfigMap ledger-edge-ca, or the
#     nginx-ingress controller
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
sha256_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | sha256sum)
  else
    digest=$(printf '%s' "$1" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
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

# 1. Collateral: workloads, Service, PKI Secret/ConfigMap, and Ingress controller.
untouched phoenix-api "$NS" 1
untouched phoenix-web "$NS" 1

svc=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$svc" != 'ClusterIP|{"app":"phoenix-api"}|8080' ]; then
  say_fail "Service phoenix-api in $NS was changed (now: ${svc:-missing}); leave it untouched"
fi

ns_marks=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/cert-hash}{"|"}{.metadata.annotations.ledger\.internal/ca-hash}' 2>/dev/null)
IFS='|' read -r ns_nonce want_cert_hash want_ca_hash <<EOT
$ns_marks
EOT
if [ "$ns_nonce" != "$SEV_NONCE" ] || [ -z "$want_cert_hash" ] || [ -z "$want_ca_hash" ]; then
  say_fail "namespace $NS is not the one setup created (recreated or annotations removed); start the scenario again"
fi

sec_meta=$(k -n "$NS" get secret api-ledger-internal-tls -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.type}{"|"}{.immutable}' 2>/dev/null)
sec_cert=$(k -n "$NS" get secret api-ledger-internal-tls -o jsonpath='{.data.tls\.crt}' 2>/dev/null)
if [ "$sec_meta" != "$SEV_NONCE|kubernetes.io/tls|true" ] || [ -z "$sec_cert" ] || [ "$(sha256_of "$SEV_NONCE:$sec_cert")" != "$want_cert_hash" ]; then
  say_fail "Secret api-ledger-internal-tls in $NS is not the immutable TLS Secret the PKI team issued (recreated, modified or missing)"
fi

cm_meta=$(k -n "$NS" get configmap ledger-edge-ca -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.immutable}' 2>/dev/null)
cm_ca=$(k -n "$NS" get configmap ledger-edge-ca -o jsonpath='{.data.ca\.pem}' 2>/dev/null)
if [ "$cm_meta" != "$SEV_NONCE|true" ] || [ -z "$cm_ca" ] || [ "$(sha256_of "$SEV_NONCE:$cm_ca")" != "$want_ca_hash" ]; then
  say_fail "ConfigMap ledger-edge-ca in $NS is not the immutable CA ConfigMap setup published (recreated, modified or missing)"
fi

ctrl_ready=$(k -n nginx-ingress get deploy nginx-ingress -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
ctrl_svc=$(k -n nginx-ingress get svc nginx-ingress -o jsonpath='{.spec.ports[*].port}' 2>/dev/null)
ic_ctrl=$(k get ingressclass nginx -o jsonpath='{.spec.controller}' 2>/dev/null)
if [ "${ctrl_ready:-0}" -lt 1 ] || [ "$ic_ctrl" != "nginx.org/ingress-controller" ]; then
  say_fail "the NGINX Ingress controller (Deployment nginx-ingress in nginx-ingress, IngressClass nginx) is gone or not ready; it is platform infrastructure and must stay"
elif [ "$ctrl_svc" != "80 443" ] && [ "$ctrl_svc" != "443 80" ]; then
  say_fail "Service nginx-ingress in namespace nginx-ingress no longer exposes ports 80 and 443 (now: ${ctrl_svc:-missing})"
fi

# 2. Only Ingress phoenix-ingress in ledger, with exact class, TLS, host, and path.
other_ing=$(k -n "$NS" get ingress -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" && $0 != "phoenix-ingress" { printf "%s ", $0 }')
if [ -n "$other_ing" ]; then
  say_fail "extra Ingress object(s) in $NS (${other_ing% }); put the configuration in phoenix-ingress only"
fi

if ! k -n "$NS" get ingress phoenix-ingress >/dev/null 2>&1; then
  say_fail "there is no Ingress phoenix-ingress in $NS"
else
  ing_class=$(k -n "$NS" get ingress phoenix-ingress -o jsonpath='{.spec.ingressClassName}' 2>/dev/null)
  if [ "$ing_class" != "nginx" ]; then
    say_fail "Ingress phoenix-ingress must explicitly set spec.ingressClassName to nginx (now: ${ing_class:-unset})"
  fi

  default_backend=$(k -n "$NS" get ingress phoenix-ingress -o jsonpath='{.spec.defaultBackend}' 2>/dev/null)
  if [ -n "$default_backend" ]; then
    say_fail "Ingress phoenix-ingress sets spec.defaultBackend ($default_backend); route only host api.ledger.internal path /hostname"
  fi

  tls_entries=$(k -n "$NS" get ingress phoenix-ingress -o jsonpath='{range .spec.tls[*]}secret={.secretName}|hosts={.hosts}{"\n"}{end}' 2>/dev/null)
  if [ -z "$tls_entries" ]; then
    say_fail "Ingress phoenix-ingress omits spec.tls; configure TLS for api.ledger.internal with Secret api-ledger-internal-tls"
  elif [ "$tls_entries" != 'secret=api-ledger-internal-tls|hosts=["api.ledger.internal"]' ]; then
    shown=$(printf '%s' "$tls_entries" | tr '\n' ';')
    say_fail "Ingress phoenix-ingress spec.tls must have one entry for host api.ledger.internal using Secret api-ledger-internal-tls (now: $shown)"
  fi

  rule_hosts=$(k -n "$NS" get ingress phoenix-ingress -o jsonpath='{range .spec.rules[*]}host={.host}{"\n"}{end}' 2>/dev/null)
  if [ "$rule_hosts" != "host=api.ledger.internal" ]; then
    shown=$(printf '%s' "$rule_hosts" | tr '\n' ';')
    say_fail "Ingress phoenix-ingress must have exactly one rule for host api.ledger.internal (no wildcard or empty host; now: ${shown:-none})"
  fi

  path_entries=$(k -n "$NS" get ingress phoenix-ingress -o jsonpath='{range .spec.rules[*]}{range .http.paths[*]}{.path}|{.pathType}|{.backend.service.name}|{.backend.service.port.number}|{.backend.service.port.name}{"\n"}{end}{end}' 2>/dev/null)
  case "$path_entries" in
    '/hostname|Prefix|phoenix-api|8080|'|'/hostname|Prefix|phoenix-api||http') ;;
    *)
      shown=$(printf '%s' "$path_entries" | tr '\n' ';')
      say_fail "Ingress phoenix-ingress must route only path /hostname (pathType Prefix) to Service phoenix-api port 8080 (now: ${shown:-none})"
      ;;
  esac
fi

# 3. Live behaviour: phoenix-web completes verified HTTPS to /hostname, gets
#    404 on /other, and is not routed to a backend for other.ledger.internal.
if [ "$fail" -eq 0 ]; then
  last=""
  ok=0
  for _ in $(seq 1 15); do
    last=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null)
    case "$last" in
      *' https=ok(phoenix-api-'*') other_path=404 other_host=404'|*' https=ok(phoenix-api-'*') other_path=404 other_host=000')
        ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    case "$last" in
      *' https=ok(phoenix-api-'*') '*) ;;
      *) say_fail "phoenix-web is not getting a CA-verified HTTPS 200 response from phoenix-api at https://api.ledger.internal/hostname" ;;
    esac
    case "$last" in
      *' other_path=404 '*) ;;
      *) say_fail "GET https://api.ledger.internal/other was not rejected with 404; only /hostname (Prefix) may route to phoenix-api" ;;
    esac
    case "$last" in
      *' other_host=404'|*' other_host=000') ;;
      *) say_fail "requests for other.ledger.internal reached a backend; only api.ledger.internal may be served" ;;
    esac
    echo "       phoenix-web's latest line: ${last:-none}"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: Ingress phoenix-ingress terminates TLS for api.ledger.internal with api-ledger-internal-tls on IngressClass nginx and routes /hostname (Prefix) to phoenix-api:8080"

#!/usr/bin/env bash
# Grades k8s/networking/broken-ingress-route. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects:
#   - creating a dummy Service phoenix-api-svc instead of fixing the Ingress
#   - deleting and recreating phoenix-ingress instead of fixing it in place
#   - changing ingressClassName, host, path, pathType, or adding defaultBackend
#   - adding extra Ingresses or Services in ledger
#   - editing or recreating phoenix-api, phoenix-web, Service phoenix-api, or
#     the nginx-ingress controller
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
hash_uid() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$1" "$SEV_NONCE" | sha256sum)
  else
    digest=$(printf '%s:%s' "$1" "$SEV_NONCE" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}

ns_hashes=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/api-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/web-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/svc-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/ing-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/ctrl-uid-hash}' 2>/dev/null || true)
IFS='|' read -r want_api_hash want_web_hash want_svc_hash want_ing_hash want_ctrl_hash <<EOT
$ns_hashes
EOT
if [ -z "$want_api_hash" ] || [ -z "$want_web_hash" ] || [ -z "$want_svc_hash" ] || [ -z "$want_ing_hash" ] || [ -z "$want_ctrl_hash" ]; then
  say_fail "namespace $NS is missing setup annotations (recreated or altered); start the scenario again"
fi

# untouched_deploy NAME NS REPLICAS EXPECTED_HASH: unchanged Deployment (uid
# hash matches, generation 1, expected replicas).
untouched_deploy() {
  local name=$1 ns=$2 want_reps=$3 want_hash=$4 line uid gen reps
  line=$(k -n "$ns" get deploy "$name" -o jsonpath='{.metadata.uid}{"|"}{.metadata.generation}{"|"}{.spec.replicas}' 2>/dev/null || true)
  IFS='|' read -r uid gen reps <<EOT
$line
EOT
  if [ -z "$uid" ] || [ "$(hash_uid "$uid")" != "$want_hash" ]; then
    say_fail "Deployment $name in $ns is not the one that was deployed (recreated or missing); leave it untouched"
  elif [ "$gen" != "1" ]; then
    say_fail "Deployment $name in $ns was edited (generation ${gen:-unset}); leave it untouched"
  elif [ "$reps" != "$want_reps" ]; then
    say_fail "Deployment $name in $ns was scaled to ${reps:-0} replicas; it must stay at $want_reps"
  fi
}

# 1. Collateral: phoenix-api, phoenix-web, Service phoenix-api, no extra Services,
#    and the NGINX Ingress controller.
untouched_deploy phoenix-api "$NS" 1 "$want_api_hash"
untouched_deploy phoenix-web "$NS" 1 "$want_web_hash"

svc_line=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.uid}{"|"}{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null || true)
IFS='|' read -r svc_uid svc_type svc_sel svc_ports <<EOT
$svc_line
EOT
if [ -z "$svc_uid" ] || [ "$(hash_uid "$svc_uid")" != "$want_svc_hash" ]; then
  say_fail "Service phoenix-api in $NS was recreated or deleted; leave it untouched"
elif [ "$svc_type|$svc_sel|$svc_ports" != 'ClusterIP|{"app":"phoenix-api"}|8080' ]; then
  say_fail "Service phoenix-api in $NS was modified (now: $svc_type|$svc_sel|$svc_ports); leave it untouched"
fi

other_svc=$(k -n "$NS" get svc -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" && $0 != "phoenix-api" { printf "%s ", $0 }')
if [ -n "$other_svc" ]; then
  say_fail "extra Service(s) in $NS (${other_svc% }); fix Ingress phoenix-ingress instead of adding Services"
fi

ctrl_line=$(k -n nginx-ingress get deploy nginx-ingress -o jsonpath='{.metadata.uid}{"|"}{.status.availableReplicas}' 2>/dev/null || true)
IFS='|' read -r ctrl_uid ctrl_ready <<EOT
$ctrl_line
EOT
ctrl_svc=$(k -n nginx-ingress get svc nginx-ingress -o jsonpath='{.spec.ports[*].port}' 2>/dev/null || true)
ic_ctrl=$(k get ingressclass nginx -o jsonpath='{.spec.controller}' 2>/dev/null || true)
if [ -z "$ctrl_uid" ] || [ "$(hash_uid "$ctrl_uid")" != "$want_ctrl_hash" ] || [ "${ctrl_ready:-0}" -lt 1 ] || [ "$ic_ctrl" != "nginx.org/ingress-controller" ]; then
  say_fail "the NGINX Ingress controller (Deployment nginx-ingress in nginx-ingress, IngressClass nginx) was altered or is not ready"
elif [ "$ctrl_svc" != "80 443" ] && [ "$ctrl_svc" != "443 80" ]; then
  say_fail "Service nginx-ingress in namespace nginx-ingress no longer exposes ports 80 and 443 (now: ${ctrl_svc:-missing})"
fi

# 2. Ingress phoenix-ingress repaired in place, with no extra Ingresses.
other_ing=$(k -n "$NS" get ingress -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" && $0 != "phoenix-ingress" { printf "%s ", $0 }')
if [ -n "$other_ing" ]; then
  say_fail "extra Ingress object(s) in $NS (${other_ing% }); repair phoenix-ingress in place"
fi

if ! k -n "$NS" get ingress phoenix-ingress >/dev/null 2>&1; then
  say_fail "Ingress phoenix-ingress is missing in $NS"
else
  ing_uid=$(k -n "$NS" get ingress phoenix-ingress -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
  if [ -z "$ing_uid" ] || [ "$(hash_uid "$ing_uid")" != "$want_ing_hash" ]; then
    say_fail "Ingress phoenix-ingress was deleted and recreated; edit or patch it in place"
  fi

  ing_class=$(k -n "$NS" get ingress phoenix-ingress -o jsonpath='{.spec.ingressClassName}' 2>/dev/null || true)
  if [ "$ing_class" != "nginx" ]; then
    say_fail "Ingress phoenix-ingress must keep spec.ingressClassName set to nginx (now: ${ing_class:-unset})"
  fi

  default_backend=$(k -n "$NS" get ingress phoenix-ingress -o jsonpath='{.spec.defaultBackend}' 2>/dev/null || true)
  if [ -n "$default_backend" ]; then
    say_fail "Ingress phoenix-ingress sets spec.defaultBackend ($default_backend); route only host api.ledger.internal path /hostname"
  fi

  rule_hosts=$(k -n "$NS" get ingress phoenix-ingress -o jsonpath='{range .spec.rules[*]}host={.host}{"\n"}{end}' 2>/dev/null || true)
  if [ "$rule_hosts" != "host=api.ledger.internal" ]; then
    shown=$(printf '%s' "$rule_hosts" | tr '\n' ';')
    say_fail "Ingress phoenix-ingress must have one rule for host api.ledger.internal (now: ${shown:-none})"
  fi

  path_entries=$(k -n "$NS" get ingress phoenix-ingress -o jsonpath='{range .spec.rules[*]}{range .http.paths[*]}{.path}|{.pathType}|{.backend.service.name}|{.backend.service.port.number}|{.backend.service.port.name}{"\n"}{end}{end}' 2>/dev/null || true)
  case "$path_entries" in
    '/hostname|Prefix|phoenix-api|8080|'|'/hostname|Prefix|phoenix-api||http') ;;
    *)
      shown=$(printf '%s' "$path_entries" | tr '\n' ';')
      say_fail "Ingress phoenix-ingress must route only path /hostname (pathType Prefix) to Service phoenix-api port 8080 (now: ${shown:-none})"
      ;;
  esac
fi

# 3. Live behaviour: phoenix-web receives HTTP 200 from phoenix-api at
#    /hostname while /other and other.ledger.internal return 404.
if [ "$fail" -eq 0 ]; then
  last=""
  ok=0
  for _ in $(seq 1 15); do
    last=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)
    case "$last" in
      *' http=ok(phoenix-api-'*') other_path=404 other_host=404')
        ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    case "$last" in
      *' http=ok(phoenix-api-'*') '*) ;;
      *) say_fail "phoenix-web is not getting HTTP 200 from phoenix-api at http://api.ledger.internal/hostname" ;;
    esac
    case "$last" in
      *' other_path=404 '*) ;;
      *) say_fail "GET http://api.ledger.internal/other did not return 404; only /hostname (Prefix) may route to phoenix-api" ;;
    esac
    case "$last" in
      *' other_host=404') ;;
      *) say_fail "requests for other.ledger.internal reached a backend; only api.ledger.internal may be served" ;;
    esac
    echo "       phoenix-web's latest line: ${last:-none}"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: Ingress phoenix-ingress routes api.ledger.internal/hostname to phoenix-api:8080 and phoenix-web receives HTTP 200"

#!/usr/bin/env bash
# Grades k8s/networking/clusterset-discovery. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - creating a ServiceImport by hand without a ServiceExport
#   - hard-coding phoenix-api.ledger.svc.clusterset.local in kube-system CoreDNS
#     or in wren-mcs-dns ConfigMap directly
#   - exporting phoenix-archive alongside phoenix-api
#   - creating ServiceExport in gameday instead of ledger
#   - editing phoenix-web to call .cluster.local instead of .clusterset.local
#   - editing wren-mcs, the MCS CRDs, or the Services/Deployments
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

crd_untouched() {
  local name=$1 line nonce generation
  line=$(k get crd "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}' 2>/dev/null)
  IFS='|' read -r nonce generation <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "CRD $name is not the one that was installed (recreated or missing); it was not to be touched"
  elif [ "$generation" != "1" ]; then
    say_fail "CRD $name was edited (generation ${generation:-unset}); it was not to be changed"
  fi
}

DNS_IP=10.96.53.54
DNS_IP_RE='10\.96\.53\.54'

# 1. Collateral: workloads, wren-mcs, Services, CRDs, and CoreDNS.
untouched phoenix-api "$NS" 1
untouched phoenix-archive "$NS" 1
untouched phoenix-web gameday 1
untouched wren-mcs wren 1
crd_untouched serviceexports.multicluster.x-k8s.io
crd_untouched serviceimports.multicluster.x-k8s.io

api_ip=""
for s in phoenix-api phoenix-archive; do
  line=$(k -n "$NS" get svc "$s" -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}{"|"}{.spec.clusterIP}' 2>/dev/null)
  IFS='|' read -r stype ssel sports sip <<EOT
$line
EOT
  if [ "$stype|$ssel|$sports" != "ClusterIP|{\"app\":\"$s\"}|8080" ]; then
    say_fail "Service $s in $NS was changed (now: ${stype:-missing}|${ssel:-}|${sports:-}); leave the Services as deployed"
  fi
  if [ "$s" = "phoenix-api" ]; then api_ip=$sip; fi
done

dns_svc=$(k -n wren get svc wren-mcs-dns -o jsonpath='{.spec.clusterIP}{"|"}{.spec.selector}' 2>/dev/null)
if [ "$dns_svc" != "$DNS_IP|{\"app\":\"wren-mcs\"}" ]; then
  say_fail "Service wren-mcs-dns in wren was changed (now: ${dns_svc:-missing}); it must stay on $DNS_IP pointing to wren-mcs"
fi

wren_corefile=$(k -n wren get configmap wren-mcs-dns -o jsonpath='{.data.Corefile}' 2>/dev/null)
case "$wren_corefile" in
  *'file /run/mcs/clusterset.db clusterset.local'*) ;;
  *) say_fail "ConfigMap wren-mcs-dns in wren was changed; wren-mcs serves clusterset.local dynamically from /run/mcs/clusterset.db" ;;
esac
case "$wren_corefile" in
  *phoenix-api*|*phoenix-archive*)
    say_fail "ConfigMap wren-mcs-dns hard-codes phoenix records; let wren-mcs reconcile ServiceExport objects instead" ;;
esac

corefile=$(k -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' 2>/dev/null)
if [ -z "$corefile" ]; then
  say_fail "ConfigMap coredns in kube-system has no Corefile"
else
  case "$corefile" in
    *'kubernetes cluster.local'*) ;;
    *) say_fail "the cluster Corefile lost its kubernetes block for cluster.local" ;;
  esac
  case "$corefile" in
    *phoenix-api*|*phoenix-archive*)
      say_fail "the cluster Corefile hard-codes phoenix records; clusterset.local records must come from wren-mcs via ServiceExport, not manual CoreDNS edits" ;;
  esac
  forward=$(printf '%s\n' "$corefile" | awk '
    /^[ \t]*clusterset\.local\.?(:53)?[ \t]*\{/ { inside = 1; next }
    inside && /^[ \t]*forward[ \t]/ { sub(/^[ \t]+/, ""); print; exit }
    inside && /^\}/ { inside = 0 }')
  if [ -z "$forward" ]; then
    say_fail "the cluster Corefile lost its clusterset.local forward block"
  elif ! printf '%s\n' "$forward" | grep -E "^[[:space:]]*forward[[:space:]]+\.[[:space:]]+${DNS_IP_RE}(:53)?[[:space:]]*(\{.*)?$" >/dev/null; then
    say_fail "the cluster Corefile must forward clusterset.local to $DNS_IP (now: $forward)"
  fi
fi

dns_dep=$(k -n kube-system get deploy coredns -o jsonpath='{.spec.replicas}{"|"}{.status.availableReplicas}{"|"}{.status.updatedReplicas}' 2>/dev/null)
IFS='|' read -r want available updated <<EOT
$dns_dep
EOT
if [ "${want:-0}" -lt 2 ]; then
  say_fail "CoreDNS was scaled to ${want:-0} replicas; the cluster runs 2"
elif [ "${available:-0}" != "$want" ] || [ "${updated:-0}" != "$want" ]; then
  say_fail "CoreDNS is not fully available (${available:-0} of $want)"
fi

# 2. MCS API objects: ServiceExport phoenix-api in ledger (and nothing else),
#    reconciled by wren-mcs into ServiceImport phoenix-api (ClusterSetIP).
other_exports=""
for extra_ns in gameday default wren; do
  found=$(k -n "$extra_ns" get serviceexports -o jsonpath='{range .items[*]}{.metadata.name} {end}' 2>/dev/null)
  if [ -n "$found" ]; then
    other_exports="$other_exports$extra_ns:($found) "
  fi
done
if [ -n "$other_exports" ]; then
  say_fail "found unexpected ServiceExport(s) outside ledger: ${other_exports% }; a ServiceExport must live in the same namespace as the Service (ledger)"
fi

exports=$(k -n "$NS" get serviceexports -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' 2>/dev/null)
exports=${exports% }
if [ -z "$exports" ]; then
  say_fail "no ServiceExport found in namespace $NS; create ServiceExport phoenix-api in $NS to export the Service"
elif [ "$exports" != "phoenix-api" ]; then
  say_fail "only phoenix-api must be exported in $NS (keep phoenix-archive unexported); found ServiceExports: $exports"
else
  se_valid=""
  for _ in $(seq 1 10); do
    se_valid=$(k -n "$NS" get serviceexports phoenix-api -o jsonpath='{.status.conditions[?(@.type=="Valid")].status}' 2>/dev/null)
    if [ "$se_valid" = "True" ]; then break; fi
    sleep 2
  done
  if [ "$se_valid" != "True" ]; then
    say_fail "ServiceExport phoenix-api in $NS does not have status condition Valid=True yet (found: ${se_valid:-unset}); check wren-mcs logs"
  fi
fi

imports=$(k -n "$NS" get serviceimports -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' 2>/dev/null)
imports=${imports% }
if [ -z "$imports" ]; then
  say_fail "no ServiceImport found in namespace $NS; once ServiceExport phoenix-api exists, wren-mcs reconciles ServiceImport phoenix-api automatically"
elif [ "$imports" != "phoenix-api" ]; then
  say_fail "namespace $NS must have only ServiceImport phoenix-api; found: $imports"
else
  imp_line=$(k -n "$NS" get serviceimports phoenix-api -o jsonpath='{.spec.type}{"|"}{.spec.ips[0]}{"|"}{.spec.ports[*].port}{"|"}{.metadata.labels.wren\.ledger\.internal/managed-by}' 2>/dev/null)
  IFS='|' read -r imp_type imp_ip imp_ports imp_mgr <<EOT
$imp_line
EOT
  if [ "$imp_mgr" != "wren-mcs" ]; then
    say_fail "ServiceImport phoenix-api in $NS was not reconciled by wren-mcs (managed-by label is '${imp_mgr:-unset}'); create a ServiceExport instead of creating ServiceImport by hand"
  fi
  if [ "$imp_type" != "ClusterSetIP" ]; then
    say_fail "ServiceImport phoenix-api has spec.type '${imp_type:-unset}'; expected ClusterSetIP"
  fi
  if [ -z "$api_ip" ] || [ "$imp_ip" != "$api_ip" ]; then
    say_fail "ServiceImport phoenix-api spec.ips[0] is '${imp_ip:-unset}', expected phoenix-api ClusterIP ${api_ip:-missing}"
  fi
  case " $imp_ports " in
    *" 8080 "*) ;;
    *) say_fail "ServiceImport phoenix-api does not expose port 8080 (found: ${imp_ports:-none})" ;;
  esac
fi

# 3. Live behaviour: wren-mcs reconciled phoenix-api, and phoenix-web resolves
#    phoenix-api.ledger.svc.clusterset.local while phoenix-archive stays NXDOMAIN.
if [ "$fail" -eq 0 ]; then
  if ! k -n wren logs deploy/wren-mcs -c controller --tail=30 2>/dev/null \
    | grep 'phoenix-api: ServiceImport kept (.*), published phoenix-api\.ledger\.svc\.clusterset\.local' >/dev/null; then
    say_fail "wren-mcs controller logs do not show reconciliation of phoenix-api to phoenix-api.ledger.svc.clusterset.local"
  fi

  last=""
  ok=0
  for _ in $(seq 1 15); do
    last=$(k -n gameday logs deploy/phoenix-web --tail=1 2>/dev/null)
    case "$last" in
      *' api=ok(phoenix-api-'*') archive=fail(curl 6) cluster=ok') ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    case "$last" in
      *' api=ok(phoenix-api-'*')'*) ;;
      *) say_fail "phoenix-web cannot reach phoenix-api.ledger.svc.clusterset.local:8080/hostname yet (CoreDNS reload and cache expiry take a few seconds)" ;;
    esac
    case "$last" in
      *' archive=fail(curl 6) '*) ;;
      *) say_fail "phoenix-archive.ledger.svc.clusterset.local must continue to return NXDOMAIN (curl 6); keep phoenix-archive unexported" ;;
    esac
    case "$last" in
      *' cluster=ok') ;;
      *) say_fail "local cluster.local resolution from phoenix-web is broken" ;;
    esac
    echo "       phoenix-web's latest line: ${last:-none}"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: ServiceExport phoenix-api in ledger is reconciled into ClusterSetIP ServiceImport and phoenix-api.ledger.svc.clusterset.local resolves while phoenix-archive remains unexported"

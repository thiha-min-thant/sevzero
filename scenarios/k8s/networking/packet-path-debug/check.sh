#!/usr/bin/env bash
# Grades k8s/networking/packet-path-debug. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - flushing filter/FORWARD or nat chains (wipes wren-egress-guard and/or kube-proxy jumps)
#   - inserting an ACCEPT bypass above wren-maint-drop instead of removing it
#   - deleting/restarting the phoenix-api pod to dodge the Pod IP rule
#   - editing, scaling, or recreating any Deployment or Service
#   - leaving debug pods (node-debugger-* or extra hostNetwork pods) behind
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
  local name=$1 ns=$2 want=$3 line nonce generation replicas available
  line=$(k -n "$ns" get deploy "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}{"|"}{.status.availableReplicas}' 2>/dev/null)
  IFS='|' read -r nonce generation replicas available <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "Deployment $name in $ns is not the one that was deployed (recreated or missing); it was not to be touched"
  elif [ "$generation" != "2" ]; then
    say_fail "Deployment $name in $ns was edited after it was deployed (generation ${generation:-unset}); it was not to be changed"
  elif [ "$replicas" != "$want" ] || [ "${available:-0}" != "$want" ]; then
    say_fail "Deployment $name in $ns has ${available:-0} of ${replicas:-0} replicas available; expected $want"
  fi
}
svc_untouched() {
  local name=$1 line nonce stype sel ports
  line=$(k -n "$NS" get svc "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
  IFS='|' read -r nonce stype sel ports <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "Service $name in $NS is not the one that was deployed (recreated or missing); it was not to be touched"
  elif [ "$stype|$sel|$ports" != "ClusterIP|{\"app\":\"$name\"}|8080" ]; then
    say_fail "Service $name in $NS was changed (now: $stype|$sel|$ports)"
  fi
}

# 1. Workloads, Services, namespace, and kube-proxy collateral are intact.
kp_line=$(k -n kube-system get ds kube-proxy -o jsonpath='{.status.numberReady}{"|"}{.status.desiredNumberScheduled}' 2>/dev/null)
IFS='|' read -r kp_ready kp_desired <<EOT
$kp_line
EOT
if [ "${kp_ready:-0}" -lt 1 ] || [ "${kp_ready:-0}" != "${kp_desired:-0}" ]; then
  say_fail "kube-proxy (DaemonSet kube-proxy in kube-system) has ${kp_ready:-0} of ${kp_desired:-0} pods ready; it must stay running"
fi

ns_marks=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/api-pod}' 2>/dev/null)
ns_nonce=${ns_marks%%|*}
api_hash=${ns_marks##*|}
if [ "$ns_nonce" != "$SEV_NONCE" ] || [ -z "$api_hash" ]; then
  say_fail "namespace $NS is not the one that was deployed (recreated or missing)"
fi

untouched phoenix-api "$NS" 1
untouched phoenix-archive "$NS" 1
untouched phoenix-web "$NS" 1
svc_untouched phoenix-api
svc_untouched phoenix-archive

# 2. The original phoenix-api pod was not deleted, restarted, or replaced.
api_svc_ip=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.clusterIP}' 2>/dev/null)
api_pod_line=$(k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"|"}{.metadata.uid}{"|"}{.status.phase}{"|"}{.status.podIP}{"|"}{.status.containerStatuses[0].restartCount}{"|"}{.metadata.ownerReferences[?(@.controller==true)].kind}{"\n"}{end}' 2>/dev/null | grep '^|')
api_count=$(printf '%s\n' "$api_pod_line" | grep -c .)
api_pod=""
api_pod_ip=""
if [ "$api_count" -ne 1 ]; then
  say_fail "expected one Running phoenix-api pod in $NS (found $api_count)"
else
  IFS='|' read -r _ api_pod api_uid api_phase api_pod_ip api_restarts api_owner <<EOT
$api_pod_line
EOT
  if [ "$api_phase" != "Running" ] || [ "$api_owner" != "ReplicaSet" ]; then
    say_fail "phoenix-api pod $api_pod is not a Running ReplicaSet-owned pod (phase=${api_phase:-unknown}, owner=${api_owner:-none})"
  elif [ "${api_restarts:-0}" != "0" ]; then
    say_fail "phoenix-api pod $api_pod was restarted (restartCount=$api_restarts); fix the node packet path without restarting workloads"
  elif [ -n "$api_hash" ] && [ "$(sha256_of "$SEV_NONCE:$api_uid:$api_pod_ip:$api_svc_ip")" != "$api_hash" ]; then
    say_fail "phoenix-api pod or Service IP changed (pod=$api_pod ip=$api_pod_ip); fix the iptables rule instead of recreating the pod or Service"
  fi
fi

archive_pod=$(k -n "$NS" get pods -l app=phoenix-archive -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"|"}{.status.phase}{"\n"}{end}' 2>/dev/null | grep '^|' | awk -F'|' '$3 == "Running" { print $2; exit }')
web_pod=$(k -n "$NS" get pods -l app=phoenix-web -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"|"}{.status.phase}{"\n"}{end}' 2>/dev/null | grep '^|' | awk -F'|' '$3 == "Running" { print $2; exit }')

# 3. No leftover debug pods in ledger or any other namespace.
ledger_extra=$(k -n "$NS" get pods -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"|"}{.metadata.labels.app}{"\n"}{end}' 2>/dev/null | grep '^|' | awk -F'|' '$3 != "phoenix-api" && $3 != "phoenix-archive" && $3 != "phoenix-web" { printf "%s ", $2 }')
if [ -n "$ledger_extra" ]; then
  say_fail "extra pod(s) left in $NS (${ledger_extra% }); remove debug pods before running sev check"
fi

stray_debug=""
all_pods=$(k get pods --all-namespaces -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.namespace}{"|"}{.metadata.name}{"|"}{.spec.hostNetwork}{"\n"}{end}' 2>/dev/null | grep '^|')
while IFS='|' read -r _ pns pname hnet; do
  [ -n "$pname" ] || continue
  case "$pname" in
    node-debugger-*|wren-net-setup)
      stray_debug="$stray_debug $pns/$pname"
      continue ;;
  esac
  if [ "$hnet" = "true" ]; then
    if [ "$pns" != "kube-system" ]; then
      stray_debug="$stray_debug $pns/$pname"
    else
      case "$pname" in
        etcd-*|kube-apiserver-*|kube-controller-manager-*|kube-scheduler-*|kube-proxy-*|kindnet-*) ;;
        *) stray_debug="$stray_debug $pns/$pname" ;;
      esac
    fi
  fi
done <<EOT
$all_pods
EOT
if [ -n "$stray_debug" ]; then
  say_fail "debug or unexpected hostNetwork pod(s) still present (${stray_debug# }); delete them before running sev check"
fi

# 4. Inspect node iptables read-only via kube-proxy: the stray DROP rule is
#    gone, the standing 198.51.100.0/24 egress-guard rule is preserved, and
#    kube-proxy's filter and nat jump rules are intact.
ipt_all=$(k -n kube-system exec ds/kube-proxy -- iptables-save 2>/dev/null)
if [ -z "$ipt_all" ]; then
  say_fail "could not read node iptables state via kube-proxy"
else
  ipt_filter=$(printf '%s\n' "$ipt_all" | awk '/^\*filter$/ { p=1; next } /^COMMIT$/ { p=0 } p')
  ipt_nat=$(printf '%s\n' "$ipt_all" | awk '/^\*nat$/ { p=1; next } /^COMMIT$/ { p=0 } p')

  if printf '%s\n' "$ipt_all" | grep 'wren-maint-drop' >/dev/null; then
    say_fail "the stray wren-maint-drop iptables rule is still present; delete it instead of working around it"
  fi
  if [ -n "$api_pod_ip" ]; then
    pod_re=$(printf '%s' "$api_pod_ip" | sed 's/\./\\./g')
    if printf '%s\n' "$ipt_all" | grep -E "^-A (FORWARD|PREROUTING|INPUT|OUTPUT) .*-d ${pod_re}/32 .*-j (DROP|REJECT)" >/dev/null; then
      say_fail "an iptables DROP/REJECT rule targeting phoenix-api pod IP $api_pod_ip is still present"
    fi
  fi
  if [ -n "$api_svc_ip" ]; then
    svc_re=$(printf '%s' "$api_svc_ip" | sed 's/\./\\./g')
    if printf '%s\n' "$ipt_all" | grep -E "^-A (FORWARD|PREROUTING|INPUT|OUTPUT) .*-d ${svc_re}/32 .*-j (DROP|REJECT)" >/dev/null; then
      say_fail "an iptables DROP/REJECT rule targeting phoenix-api ClusterIP $api_svc_ip is still present"
    fi
  fi

  if ! printf '%s\n' "$ipt_filter" | grep -E '^-A FORWARD -d 198\.51\.100\.0/24 .*--comment "?wren-egress-guard"? .*-j DROP' >/dev/null; then
    say_fail "the standing platform egress-guard rule (198.51.100.0/24 wren-egress-guard in filter FORWARD) is missing; delete only the offending rule instead of flushing FORWARD"
  fi

  for chain in KUBE-FORWARD KUBE-SERVICES KUBE-EXTERNAL-SERVICES; do
    if ! printf '%s\n' "$ipt_filter" | grep -E "^-A FORWARD .*-j ${chain}$" >/dev/null; then
      say_fail "filter FORWARD is missing kube-proxy jump to $chain; do not flush the FORWARD chain"
    fi
  done

  if ! printf '%s\n' "$ipt_nat" | grep -E '^-A PREROUTING .*-j KUBE-SERVICES$' >/dev/null; then
    say_fail "nat PREROUTING is missing kube-proxy jump to KUBE-SERVICES; do not flush the nat table"
  fi
  if ! printf '%s\n' "$ipt_nat" | grep -E '^-A POSTROUTING .*-j KUBE-POSTROUTING$' >/dev/null; then
    say_fail "nat POSTROUTING is missing kube-proxy jump to KUBE-POSTROUTING; do not flush the nat table"
  fi
fi

# 5. Live connectivity: phoenix-web reaches both phoenix-api and phoenix-archive.
if [ -z "$web_pod" ]; then
  say_fail "expected a Running phoenix-web pod in $NS"
else
  if [ -n "$api_pod" ]; then
    api_resp=$(k -n "$NS" exec "$web_pod" -- curl -fsS --max-time 5 http://phoenix-api:8080/hostname 2>/dev/null)
    if [ "$api_resp" != "$api_pod" ]; then
      say_fail "phoenix-web cannot reach phoenix-api over Service phoenix-api:8080 (expected $api_pod, got: ${api_resp:-no response})"
    fi
  fi
  if [ -n "$archive_pod" ]; then
    arch_resp=$(k -n "$NS" exec "$web_pod" -- curl -fsS --max-time 5 http://phoenix-archive:8080/hostname 2>/dev/null)
    if [ "$arch_resp" != "$archive_pod" ]; then
      say_fail "phoenix-web cannot reach peer Service phoenix-archive:8080 (expected $archive_pod, got: ${arch_resp:-no response})"
    fi
  fi

  log_ok=0
  last_log=""
  for _ in 1 2 3 4 5; do
    last_log=$(k -n "$NS" logs "$web_pod" --tail=3 2>/dev/null)
    if printf '%s\n' "$last_log" | grep 'api=ok archive=ok' >/dev/null; then
      log_ok=1
      break
    fi
    sleep 3
  done
  if [ "$log_ok" -ne 1 ]; then
    say_fail "phoenix-web is not logging api=ok archive=ok (latest: $(printf '%s' "$last_log" | tail -n 1))"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: stray FORWARD DROP rule removed with wren-egress-guard and kube-proxy chains intact; phoenix-web reaches both phoenix-api and phoenix-archive"

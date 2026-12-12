#!/usr/bin/env bash
# Grades k8s/dns/build-custom-dns-pod. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; runs on the host with kubectl only,
# written for bash 3.2.
#
# Rejects:
#   - Pod phoenix-resolver missing, not Running/Ready, or terminating
#   - dnsPolicy other than None
#   - dnsConfig missing kube-dns ClusterIP, ledger.svc.cluster.local search
#     domain, or ndots:2 option
#   - /etc/resolv.conf inside the pod not matching the required settings
#   - hostAliases or /etc/hosts entries faking phoenix-api resolution
#   - live DNS resolution of short name phoenix-api failing to return the
#     phoenix-api Service ClusterIP
#   - editing or recreating phoenix-api Deployment or Service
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

# 1. Collateral: phoenix-api Deployment and Service must stay untouched.
ns_hashes=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/api-deploy-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/api-svc-uid-hash}' 2>/dev/null || true)
IFS='|' read -r want_deploy_hash want_svc_hash <<EOT
$ns_hashes
EOT

deploy_line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.uid}{"|"}{.metadata.generation}{"|"}{.spec.replicas}' 2>/dev/null || true)
IFS='|' read -r deploy_uid deploy_gen deploy_reps <<EOT
$deploy_line
EOT
if [ -z "$want_deploy_hash" ] || [ -z "$deploy_uid" ] || [ "$(hash_uid "$deploy_uid")" != "$want_deploy_hash" ] || [ "$deploy_gen" != "1" ] || [ "$deploy_reps" != "1" ]; then
  say_fail "Deployment phoenix-api in $NS was modified or recreated; leave it untouched"
fi

svc_line=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.uid}{"|"}{.spec.type}{"|"}{.spec.clusterIP}{"|"}{.spec.ports[0].port}' 2>/dev/null || true)
IFS='|' read -r svc_uid svc_type api_svc_ip svc_port <<EOT
$svc_line
EOT
if [ -z "$want_svc_hash" ] || [ -z "$svc_uid" ] || [ "$(hash_uid "$svc_uid")" != "$want_svc_hash" ] || [ "$svc_type" != "ClusterIP" ] || [ "$svc_port" != "8080" ] || [ -z "$api_svc_ip" ]; then
  say_fail "Service phoenix-api in $NS was modified or recreated; leave it untouched"
fi

kube_dns_ip=$(k -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)
if [ -z "$kube_dns_ip" ]; then
  say_fail "Service kube-dns in kube-system is missing or has no ClusterIP"
fi

# 2. Pod phoenix-resolver exists, is Running and Ready, and is not terminating.
pod_line=$(k -n "$NS" get pod phoenix-resolver -o jsonpath='{.metadata.deletionTimestamp}{"|"}{.status.phase}{"|"}{.status.conditions[?(@.type=="Ready")].status}{"|"}{.spec.dnsPolicy}' 2>/dev/null || true)
if [ -z "$pod_line" ]; then
  say_fail "Pod phoenix-resolver does not exist in namespace $NS"
  exit 1
fi

IFS='|' read -r pod_del pod_phase pod_ready dns_policy <<EOT
$pod_line
EOT
if [ -n "$pod_del" ]; then
  say_fail "Pod phoenix-resolver is terminating; wait for a fresh Running pod"
fi
if [ "$pod_phase" != "Running" ] || [ "$pod_ready" != "True" ]; then
  say_fail "Pod phoenix-resolver is not Running and Ready (phase=${pod_phase:-none}, ready=${pod_ready:-none})"
fi

# 3. Spec checks: dnsPolicy=None, nameservers, searches, ndots=2, no hostAliases.
if [ "$dns_policy" != "None" ]; then
  say_fail "Pod phoenix-resolver has dnsPolicy '${dns_policy:-empty}'; set dnsPolicy to None"
fi

nameservers=$(k -n "$NS" get pod phoenix-resolver -o jsonpath='{range .spec.dnsConfig.nameservers[*]}{@}{"\n"}{end}' 2>/dev/null || true)
if [ -n "$kube_dns_ip" ] && ! printf '%s\n' "$nameservers" | grep -Fx "$kube_dns_ip" >/dev/null; then
  say_fail "Pod phoenix-resolver dnsConfig.nameservers does not include kube-dns ClusterIP ($kube_dns_ip)"
fi

searches=$(k -n "$NS" get pod phoenix-resolver -o jsonpath='{range .spec.dnsConfig.searches[*]}{@}{"\n"}{end}' 2>/dev/null || true)
if ! printf '%s\n' "$searches" | grep -Fx 'ledger.svc.cluster.local' >/dev/null; then
  say_fail "Pod phoenix-resolver dnsConfig.searches does not include ledger.svc.cluster.local"
fi

options=$(k -n "$NS" get pod phoenix-resolver -o jsonpath='{range .spec.dnsConfig.options[*]}{.name}={.value}{"\n"}{end}' 2>/dev/null || true)
if ! printf '%s\n' "$options" | grep -Fx 'ndots=2' >/dev/null; then
  say_fail "Pod phoenix-resolver dnsConfig.options does not set name: ndots, value: \"2\""
fi

host_aliases=$(k -n "$NS" get pod phoenix-resolver -o jsonpath='{.spec.hostAliases}' 2>/dev/null || true)
if [ -n "$host_aliases" ] && [ "$host_aliases" != "[]" ]; then
  say_fail "Pod phoenix-resolver defines hostAliases; resolve phoenix-api through DNS instead"
fi

# 4. Live /etc/resolv.conf, /etc/hosts, and DNS resolution inside the pod.
if [ "$pod_phase" = "Running" ] && [ "$pod_ready" = "True" ] && [ -z "$pod_del" ]; then
  resolv=$(k -n "$NS" exec phoenix-resolver -- cat /etc/resolv.conf 2>/dev/null || true)
  if [ -z "$resolv" ]; then
    say_fail "could not read /etc/resolv.conf inside Pod phoenix-resolver"
  else
    if [ -n "$kube_dns_ip" ] && ! printf '%s\n' "$resolv" | grep -E "^nameserver[[:space:]]+$kube_dns_ip([[:space:]]|$)" >/dev/null; then
      say_fail "/etc/resolv.conf in phoenix-resolver does not list 'nameserver $kube_dns_ip'"
    fi
    if ! printf '%s\n' "$resolv" | awk '/^search[[:space:]]/ { for (i=2; i<=NF; i++) if ($i == "ledger.svc.cluster.local") found=1 } END { exit (found ? 0 : 1) }'; then
      say_fail "/etc/resolv.conf in phoenix-resolver does not include search domain ledger.svc.cluster.local"
    fi
    if ! printf '%s\n' "$resolv" | awk '/^options[[:space:]]/ { for (i=2; i<=NF; i++) if ($i == "ndots:2") found=1 } END { exit (found ? 0 : 1) }'; then
      say_fail "/etc/resolv.conf in phoenix-resolver does not include 'options ndots:2'"
    fi
  fi

  hosts_content=$(k -n "$NS" exec phoenix-resolver -- cat /etc/hosts 2>/dev/null || true)
  if printf '%s\n' "$hosts_content" | grep -E '(^|[[:space:]])phoenix-api([[:space:]]|$)' >/dev/null; then
    say_fail "/etc/hosts in phoenix-resolver contains a manual phoenix-api entry; use DNS resolution"
  fi

  if [ -n "$api_svc_ip" ]; then
    resolved=$(k -n "$NS" exec phoenix-resolver -- sh -c 'getent hosts phoenix-api 2>/dev/null || nslookup phoenix-api 2>/dev/null' 2>/dev/null || true)
    if ! printf '%s\n' "$resolved" | grep -F "$api_svc_ip" >/dev/null; then
      say_fail "live DNS lookup of short name 'phoenix-api' inside phoenix-resolver did not return Service ClusterIP $api_svc_ip (got: ${resolved:-empty})"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: Pod phoenix-resolver uses dnsPolicy None with custom dnsConfig (kube-dns, ledger.svc.cluster.local, ndots:2) and resolves phoenix-api to $api_svc_ip"

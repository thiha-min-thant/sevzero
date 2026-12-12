#!/usr/bin/env bash
# Grades k8s/dns/partner-host-in-coredns: verifies CoreDNS Corefile hosts +
# fallthrough + rewrite + intact kubernetes/forward plugins, live wren-probe
# resolution (both app.ledger.test and a second wildcard name), and untouched
# collateral pods/services via salted UID hashes.
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"

NS=ledger
FAIL=0
say_fail() {
  echo "FAIL: $*"
  FAIL=1
}
k() { kubectl --request-timeout=30s "$@"; }
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | cut -c1-16
  else
    printf '%s' "$1" | shasum -a 256 | cut -c1-16
  fi
}

# 1. CoreDNS deployment ready and Corefile retains required plugins + adds hosts/fallthrough/rewrite
cdns_ready=$(k -n kube-system get deploy coredns -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)
if [ "${cdns_ready:-0}" -lt 1 ]; then
  say_fail "kube-system/coredns has no ready replicas"
fi

corefile=$(k -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' 2>/dev/null || true)
if [ -z "$corefile" ]; then
  say_fail "kube-system/coredns ConfigMap Corefile is missing"
else
  case "$corefile" in
    *'kubernetes cluster.local'*) ;;
    *) say_fail "Corefile must keep the 'kubernetes cluster.local' plugin" ;;
  esac
  case "$corefile" in
    *'forward'*) ;;
    *) say_fail "Corefile must keep the 'forward' plugin" ;;
  esac
  case "$corefile" in
    *'hosts'*) ;;
    *) say_fail "Corefile is missing a 'hosts' block for ledger-partner.internal" ;;
  esac
  case "$corefile" in
    *'10.96.77.20'*'ledger-partner.internal'*) ;;
    *) say_fail "Corefile hosts block must map 10.96.77.20 to ledger-partner.internal" ;;
  esac
  case "$corefile" in
    *'fallthrough'*) ;;
    *) say_fail "Corefile hosts block must include 'fallthrough'" ;;
  esac
  case "$corefile" in
    *'rewrite'*) ;;
    *) say_fail "Corefile is missing a 'rewrite' rule for *.ledger.test" ;;
  esac
fi

# 2. Collateral integrity (wren-probe pod & deployment must be the exact original objects, no hostAliases)
probe_pod_uid=$(k -n "$NS" get pod -l app=wren-probe -o jsonpath='{.items[0].metadata.uid}' 2>/dev/null || true)
probe_dep_uid=$(k -n "$NS" get deploy wren-probe -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
api_svc_uid=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
partner_svc_uid=$(k -n "$NS" get svc phoenix-partner -o jsonpath='{.metadata.uid}' 2>/dev/null || true)

ns_pp_h=$(k get ns "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/probe-pod-hash}' 2>/dev/null || true)
ns_pd_h=$(k get ns "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/probe-dep-hash}' 2>/dev/null || true)
ns_as_h=$(k get ns "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/api-svc-hash}' 2>/dev/null || true)
ns_ps_h=$(k get ns "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/partner-svc-hash}' 2>/dev/null || true)

if [ -z "$probe_dep_uid" ] || [ "$(sha256_of "${probe_dep_uid}:${SEV_NONCE}")" != "$ns_pd_h" ]; then
  say_fail "Deployment ledger/wren-probe was recreated or deleted"
fi
if [ -z "$probe_pod_uid" ] || [ "$(sha256_of "${probe_pod_uid}:${SEV_NONCE}")" != "$ns_pp_h" ]; then
  say_fail "Pod ledger/wren-probe was restarted or recreated (do not add hostAliases or edit wren-probe)"
fi
if [ -z "$api_svc_uid" ] || [ "$(sha256_of "${api_svc_uid}:${SEV_NONCE}")" != "$ns_as_h" ]; then
  say_fail "Service ledger/phoenix-api was modified or deleted"
fi
if [ -z "$partner_svc_uid" ] || [ "$(sha256_of "${partner_svc_uid}:${SEV_NONCE}")" != "$ns_ps_h" ]; then
  say_fail "Service ledger/phoenix-partner was modified or deleted"
fi

# 3. Live behavior: wren-probe logs show all three OK AND a second wildcard name resolves via CoreDNS
last_log=$(k -n "$NS" logs deploy/wren-probe --tail=1 2>/dev/null || true)
if [ "$last_log" != "partner=ok rewrite=ok cluster=ok" ]; then
  say_fail "wren-probe latest log is '${last_log:-none}', want 'partner=ok rewrite=ok cluster=ok'"
fi

# Confirm wildcard rewrite works for a fresh subdomain too (not just hardcoded app.ledger.test)
probe_hosts=$(k -n "$NS" exec deploy/wren-probe -- cat /etc/hosts 2>/dev/null || true)
case "$probe_hosts" in
  *'ledger-partner.internal'*|*'ledger.test'*)
    say_fail "wren-probe /etc/hosts was modified instead of configuring CoreDNS"
    ;;
esac

wild_reply=$(k -n "$NS" exec deploy/wren-probe -- curl -fsS --max-time 3 "http://check-${SEV_NONCE%????????????????????????}.ledger.test:8080/hostname" 2>/dev/null || true)
case "$wild_reply" in
  phoenix-api-*) ;;
  *) say_fail "wildcard rewrite *.ledger.test did not resolve to phoenix-api (got '${wild_reply:-no reply}')" ;;
esac

if [ "$FAIL" -eq 0 ]; then
  echo "OK: CoreDNS serves ledger-partner.internal (10.96.77.20) with fallthrough, rewrites *.ledger.test to phoenix-api, and keeps cluster DNS working"
fi
exit "$FAIL"

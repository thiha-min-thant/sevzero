#!/usr/bin/env bash
set -uo pipefail

FAIL=0
say_fail() {
  echo "FAIL: $*"
  FAIL=1
}

instance_of() {
  printf '%s:linux/network/nftables-service-firewall' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

# 1. Both backend systemd services must still be active (do not stop phoenix-admin)
for svc in phoenix-api.service phoenix-admin.service; do
  st=$(systemctl is-active "$svc" 2>/dev/null || true)
  if [[ "$st" != "active" ]]; then
    say_fail "$svc must remain active (got '${st:-unknown}'; block port 9090 in nftables instead)"
  fi
done

# 2. nftables.service must be enabled at boot
nft_en=$(systemctl is-enabled nftables.service 2>/dev/null || true)
if [[ "$nft_en" != "enabled" ]]; then
  say_fail "nftables.service is not enabled at boot (state: ${nft_en:-unknown})"
fi

# 3. Persistent /etc/nftables.conf must validate cleanly and define inet ledger_fw
if [[ ! -f /etc/nftables.conf ]]; then
  say_fail "/etc/nftables.conf is missing"
else
  if ! nft -c -f /etc/nftables.conf >/dev/null 2>&1; then
    say_fail "/etc/nftables.conf failed syntax validation (nft -c -f /etc/nftables.conf)"
  fi
  conf_body=$(cat /etc/nftables.conf 2>/dev/null || true)
  if [[ "$conf_body" != *"table inet ledger_fw"* ]]; then
    say_fail "/etc/nftables.conf must define 'table inet ledger_fw'"
  fi
fi

# 4. Active kernel ruleset must contain table inet ledger_fw with input hook, 8080 accept, 9090 drop/reject
live_table=$(nft list table inet ledger_fw 2>/dev/null || true)
if [[ -z "$live_table" ]]; then
  say_fail "active kernel ruleset does not contain table inet ledger_fw"
else
  if [[ "$live_table" != *"hook input"* ]]; then
    say_fail "table inet ledger_fw is missing an input hook chain"
  fi
  if ! grep -E 'tcp dport 8080 accept' <<< "$live_table" >/dev/null 2>&1; then
    say_fail "table inet ledger_fw must explicitly allow tcp dport 8080"
  fi
  if ! grep -E 'tcp dport 9090 (drop|reject)' <<< "$live_table" >/dev/null 2>&1; then
    say_fail "table inet ledger_fw must drop or reject tcp dport 9090"
  fi
fi

# 5. Live behavior: 8080 responds with session token, 9090 is blocked
api_reply=$(curl -fsS --max-time 2 http://127.0.0.1:8080/ 2>/dev/null || true)
if [[ "$api_reply" != "api-ok-${INST}" ]]; then
  say_fail "phoenix-api on TCP 8080 is not reachable (got '${api_reply:-no reply}')"
fi

admin_reply=$(curl -fsS --max-time 2 http://127.0.0.1:9090/ 2>/dev/null || true)
if [[ -n "$admin_reply" ]]; then
  say_fail "phoenix-admin on TCP 9090 is still reachable (got '${admin_reply}')"
fi

if [[ "$FAIL" -eq 0 ]]; then
  echo "OK: nftables inet ledger_fw active and enabled, TCP 8080 reachable, TCP 9090 blocked with both services running"
fi
exit "$FAIL"

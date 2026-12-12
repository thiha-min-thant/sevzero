#!/usr/bin/env bash
set -uo pipefail

FAIL=0
say_fail() {
  echo "FAIL: $*"
  FAIL=1
}

instance_of() {
  printf '%s:linux/kernel/fix-sysctl-override' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

# 1. Collateral: /etc/sysctl.d/50-ledger-proxy.conf must remain intact
expected_proxy=$(cat <<EOF
# Ledger Phoenix proxy forwarding policy (instance ${INST})
net.ipv4.ip_forward = 1
net.ipv4.conf.all.rp_filter = 1
EOF
)
if [[ ! -f /etc/sysctl.d/50-ledger-proxy.conf ]]; then
  say_fail "/etc/sysctl.d/50-ledger-proxy.conf is missing"
elif [[ "$(cat /etc/sysctl.d/50-ledger-proxy.conf 2>/dev/null || true)" != "$expected_proxy" ]]; then
  say_fail "/etc/sysctl.d/50-ledger-proxy.conf was modified"
fi

# 2. Live kernel state
live_fwd=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || true)
if [[ "$live_fwd" != "1" ]]; then
  say_fail "live kernel parameter net.ipv4.ip_forward is '${live_fwd:-unknown}' (expected 1; run sysctl --system)"
fi

live_rp=$(sysctl -n net.ipv4.conf.all.rp_filter 2>/dev/null || true)
if [[ "$live_rp" != "1" ]]; then
  say_fail "live kernel parameter net.ipv4.conf.all.rp_filter is '${live_rp:-unknown}' (expected 1)"
fi

# 3. Injection removed or fixed in /etc/sysctl.d/99-override.conf
if [[ -f /etc/sysctl.d/99-override.conf ]]; then
  if awk '
    /^[[:space:]]*(#|;|$)/ { next }
    {
      gsub(/[[:space:]]+/, "", $0)
      if ($0 == "net.ipv4.ip_forward=0") { found=1 }
    }
    END { exit(found ? 0 : 1) }
  ' /etc/sysctl.d/99-override.conf; then
    say_fail "/etc/sysctl.d/99-override.conf still sets net.ipv4.ip_forward = 0"
  fi
fi

# 4. Effective persistent configuration across /etc/sysctl.d/*.conf and /etc/sysctl.conf
effective_fwd=""
for f in /etc/sysctl.d/*.conf /etc/sysctl.conf; do
  [[ -f "$f" ]] || continue
  val=$(awk '
    /^[[:space:]]*(#|;|$)/ { next }
    {
      gsub(/[[:space:]]+/, "", $0)
      if ($0 ~ /^net\.ipv4\.ip_forward=/) {
        sub(/^net\.ipv4\.ip_forward=/, "", $0)
        v=$0
      }
    }
    END { if (v != "") print v }
  ' "$f")
  if [[ -n "$val" ]]; then
    effective_fwd="$val"
  fi
done

if [[ "$effective_fwd" != "1" ]]; then
  say_fail "persistent sysctl configuration resolves net.ipv4.ip_forward to '${effective_fwd:-unset}' (expected 1)"
fi

if [[ "$FAIL" -eq 0 ]]; then
  echo "OK: net.ipv4.ip_forward is 1 both live and persistently with 50-ledger-proxy.conf intact"
fi
exit "$FAIL"

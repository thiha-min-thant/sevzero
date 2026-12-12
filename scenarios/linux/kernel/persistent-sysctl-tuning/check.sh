#!/usr/bin/env bash
set -uo pipefail

FAIL=0
say_fail() {
  echo "FAIL: $*"
  FAIL=1
}

instance_of() {
  printf '%s:linux/kernel/persistent-sysctl-tuning' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

# 1. Collateral baseline file must stay intact
expected_base=$(cat <<EOF
# Ledger baseline kernel hardening (instance=${INST})
net.ipv4.tcp_syncookies = 1
EOF
)
if [[ ! -f /etc/sysctl.d/50-ledger-baseline.conf ]]; then
  say_fail "/etc/sysctl.d/50-ledger-baseline.conf is missing"
elif [[ "$(cat /etc/sysctl.d/50-ledger-baseline.conf 2>/dev/null || true)" != "$expected_base" ]]; then
  say_fail "/etc/sysctl.d/50-ledger-baseline.conf was modified"
fi

# 2. Live kernel values
ip_fwd=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || true)
somax=$(sysctl -n net.core.somaxconn 2>/dev/null || true)
swap=$(sysctl -n vm.swappiness 2>/dev/null || true)
syn=$(sysctl -n net.ipv4.tcp_syncookies 2>/dev/null || true)

if [[ "$ip_fwd" != "1" ]]; then
  say_fail "live net.ipv4.ip_forward is '${ip_fwd:-unknown}', want 1"
fi
if [[ "$somax" != "4096" ]]; then
  say_fail "live net.core.somaxconn is '${somax:-unknown}', want 4096"
fi
if [[ "$swap" != "10" ]]; then
  say_fail "live vm.swappiness is '${swap:-unknown}', want 10"
fi
if [[ "$syn" != "1" ]]; then
  say_fail "live net.ipv4.tcp_syncookies is '${syn:-unknown}', want 1"
fi

# 3. Persistent drop-in file /etc/sysctl.d/99-ledger-tuning.conf
conf=/etc/sysctl.d/99-ledger-tuning.conf
if [[ ! -f "$conf" ]]; then
  say_fail "$conf does not exist (settings must persist across reboot)"
else
  # Parse non-comment key=value lines cleanly
  parsed=$(awk '
    /^[[:space:]]*(#|;|$)/ { next }
    {
      gsub(/[[:space:]]+/, "")
      print
    }
  ' "$conf")
  for want in "net.ipv4.ip_forward=1" "net.core.somaxconn=4096" "vm.swappiness=10"; do
    if ! grep -Fx "$want" <<< "$parsed" >/dev/null 2>&1; then
      say_fail "$conf is missing persistent setting '$want'"
    fi
  done
fi

if [[ "$FAIL" -eq 0 ]]; then
  echo "OK: persistent sysctl drop-in 99-ledger-tuning.conf configured and active in kernel"
fi
exit "$FAIL"

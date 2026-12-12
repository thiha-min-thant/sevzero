#!/usr/bin/env bash
set -euo pipefail

instance_of() {
  printf '%s:linux/kernel/persistent-sysctl-tuning' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

mkdir -p /etc/sysctl.d
rm -f /etc/sysctl.d/99-ledger-tuning.conf

cat > /etc/sysctl.d/50-ledger-baseline.conf <<EOF
# Ledger baseline kernel hardening (instance=${INST})
net.ipv4.tcp_syncookies = 1
EOF
chmod 0644 /etc/sysctl.d/50-ledger-baseline.conf

# Set starting runtime values that differ from the target state.
sysctl -w net.ipv4.ip_forward=0 >/dev/null
sysctl -w net.core.somaxconn=1024 >/dev/null
sysctl -w vm.swappiness=60 >/dev/null
sysctl -w net.ipv4.tcp_syncookies=1 >/dev/null

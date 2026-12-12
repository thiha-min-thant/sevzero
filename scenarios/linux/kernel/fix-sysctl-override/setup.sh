#!/usr/bin/env bash
set -euo pipefail

instance_of() {
  printf '%s:linux/kernel/fix-sysctl-override' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

mkdir -p /etc/sysctl.d

cat > /etc/sysctl.d/50-ledger-proxy.conf <<EOF
# Ledger Phoenix proxy forwarding policy (instance ${INST})
net.ipv4.ip_forward = 1
net.ipv4.conf.all.rp_filter = 1
EOF
chmod 0644 /etc/sysctl.d/50-ledger-proxy.conf

cat > /etc/sysctl.d/99-override.conf <<'EOF'
# Legacy hardening drop-in overriding proxy forwarding
net.ipv4.ip_forward = 0
EOF
chmod 0644 /etc/sysctl.d/99-override.conf

sysctl --system >/dev/null 2>&1

if [[ "$(sysctl -n net.ipv4.ip_forward 2>/dev/null || true)" != "0" ]]; then
  echo "setup: expected net.ipv4.ip_forward=0 after applying override" >&2
  exit 1
fi

#!/usr/bin/env bash
set -euo pipefail

cat > /etc/ssh/sshd_config.d/99-ledger.conf <<'EOF'
# Ledger host SSH hardening policy
PermitRootLogin no
PasswordAuthentication no
MaxAuthTries 3
EOF
chmod 0644 /etc/ssh/sshd_config.d/99-ledger.conf

sshd -t
systemctl reload ssh.service

if ! systemctl is-active --quiet ssh.service; then
  echo "solution: ssh.service is not active after reload" >&2
  exit 1
fi

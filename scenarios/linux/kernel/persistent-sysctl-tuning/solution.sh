#!/usr/bin/env bash
set -euo pipefail

cat > /etc/sysctl.d/99-ledger-tuning.conf <<'EOF'
net.ipv4.ip_forward = 1
net.core.somaxconn = 4096
vm.swappiness = 10
EOF
chmod 0644 /etc/sysctl.d/99-ledger-tuning.conf

sysctl --system >/dev/null

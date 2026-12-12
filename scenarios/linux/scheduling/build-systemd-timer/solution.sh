#!/usr/bin/env bash
set -euo pipefail

cat > /etc/systemd/system/phoenix-audit.service <<'EOF'
[Unit]
Description=Ledger Phoenix Audit Probe

[Service]
Type=oneshot
ExecStart=/usr/local/bin/phoenix-audit
EOF
chmod 0644 /etc/systemd/system/phoenix-audit.service

cat > /etc/systemd/system/phoenix-audit.timer <<'EOF'
[Unit]
Description=Run Ledger Phoenix Audit Probe every 5 seconds

[Timer]
OnBootSec=5s
OnUnitActiveSec=5s
AccuracySec=1s
Unit=phoenix-audit.service

[Install]
WantedBy=timers.target
EOF
chmod 0644 /etc/systemd/system/phoenix-audit.timer

systemctl daemon-reload
systemctl enable --now phoenix-audit.timer

for _ in $(seq 1 15); do
  if systemctl is-active --quiet phoenix-audit.timer && [[ -f /var/lib/ledger/audit.log ]]; then
    exit 0
  fi
  sleep 1
done

echo "phoenix-audit.timer did not trigger phoenix-audit.service in time" >&2
systemctl status phoenix-audit.timer phoenix-audit.service --no-pager >&2 || true
exit 1

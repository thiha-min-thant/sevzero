#!/usr/bin/env bash
set -euo pipefail

cat > /etc/systemd/system/phoenix-worker.service <<'EOF'
[Unit]
Description=Ledger Phoenix Queue Worker
After=network.target

[Service]
Type=simple
User=sev
Group=sev
EnvironmentFile=/etc/ledger/worker.env
ExecStart=/usr/local/bin/phoenix-worker
Restart=on-failure
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now phoenix-worker.service

for _ in $(seq 1 15); do
  if systemctl is-active --quiet phoenix-worker.service && [[ -f /var/lib/ledger/status/worker.status ]]; then
    exit 0
  fi
  sleep 1
done

echo "phoenix-worker.service did not become active in time" >&2
systemctl status phoenix-worker.service --no-pager >&2 || true
exit 1

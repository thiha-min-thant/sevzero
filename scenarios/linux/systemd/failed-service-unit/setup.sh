#!/usr/bin/env bash
set -euo pipefail

instance_of() {
  printf '%s:linux/systemd/failed-service-unit' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

mkdir -p /etc/ledger /var/lib/ledger/queue /var/lib/ledger/status /usr/local/bin
chown -R sev:sev /var/lib/ledger

cat > /etc/ledger/worker.env <<EOF
LEDGER_QUEUE_DIR=/var/lib/ledger/queue
LEDGER_STATUS_FILE=/var/lib/ledger/status/worker.status
LEDGER_INSTANCE=${INST}
EOF
chmod 0644 /etc/ledger/worker.env

cat > /usr/local/bin/phoenix-worker <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if [[ $# -gt 0 ]]; then
  echo "phoenix-worker: unknown argument: $1" >&2
  exit 2
fi

if [[ -z "${LEDGER_QUEUE_DIR:-}" || -z "${LEDGER_STATUS_FILE:-}" || -z "${LEDGER_INSTANCE:-}" ]]; then
  echo "phoenix-worker: required LEDGER_* environment variables are missing" >&2
  exit 3
fi

mkdir -p "$(dirname "$LEDGER_STATUS_FILE")"

while true; do
  ts=$(date +%s)
  tmp="${LEDGER_STATUS_FILE}.tmp.$$"
  printf 'pid=%s\nuser=%s\ninstance=%s\nts=%s\n' "$$" "$(id -un)" "$LEDGER_INSTANCE" "$ts" > "$tmp"
  mv -f "$tmp" "$LEDGER_STATUS_FILE"
  echo "phoenix-worker heartbeat ok instance=${LEDGER_INSTANCE} pid=$$"
  sleep 1
done
EOF
chmod 0755 /usr/local/bin/phoenix-worker

cat > /etc/systemd/system/phoenix-worker.service <<'EOF'
[Unit]
Description=Ledger Phoenix Queue Worker
After=network.target

[Service]
Type=simple
User=sev
Group=sev
EnvironmentFile=/etc/ledger/worker.env.missing
ExecStart=/usr/local/bin/phoenix-worker --bad-flag
Restart=no
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 /etc/systemd/system/phoenix-worker.service

rm -f /var/lib/ledger/status/worker.status
systemctl daemon-reload
systemctl disable phoenix-worker.service >/dev/null 2>&1 || true
systemctl reset-failed phoenix-worker.service >/dev/null 2>&1 || true
# Start once so the broken state and journald failure entry are immediately visible.
systemctl start phoenix-worker.service >/dev/null 2>&1 || true

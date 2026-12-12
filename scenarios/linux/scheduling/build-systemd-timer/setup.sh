#!/usr/bin/env bash
set -euo pipefail

instance_of() {
  printf '%s:linux/scheduling/build-systemd-timer' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

mkdir -p /etc/ledger /var/lib/ledger /usr/local/bin
chown -R sev:sev /var/lib/ledger

cat > /etc/ledger/audit.env <<EOF
LEDGER_AUDIT_LOG=/var/lib/ledger/audit.log
LEDGER_INSTANCE=${INST}
EOF
chmod 0644 /etc/ledger/audit.env

cat > /usr/local/bin/phoenix-audit <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=/dev/null
source /etc/ledger/audit.env

ts=$(date +%s)
printf 'ts=%s instance=%s pid=%s\n' "$ts" "$LEDGER_INSTANCE" "$$" >> "$LEDGER_AUDIT_LOG"
echo "phoenix-audit ok instance=${LEDGER_INSTANCE} ts=${ts}"
EOF
chmod 0755 /usr/local/bin/phoenix-audit

systemctl disable --now phoenix-audit.timer >/dev/null 2>&1 || true
systemctl stop phoenix-audit.service >/dev/null 2>&1 || true
rm -f /etc/systemd/system/phoenix-audit.service /etc/systemd/system/phoenix-audit.timer /var/lib/ledger/audit.log
systemctl daemon-reload

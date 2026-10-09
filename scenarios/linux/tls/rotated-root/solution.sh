#!/usr/bin/env bash
# Reference fix: add the new root to the bundle, keep the old one.
set -euo pipefail

BUNDLE=/etc/ledger-reporter/ca-bundle.pem
STATUS=/var/lib/ledger-reporter/status/ledger-reporter.status

cat "$BUNDLE" /etc/ledger-reporter/incoming/ledger-root-ca-g2.pem > "$BUNDLE.new"
chmod 0644 "$BUNDLE.new"
mv "$BUNDLE.new" "$BUNDLE"

for _ in $(seq 1 15); do
  if grep -q '^ledger-gateway=ok ledger-archive=ok ' "$STATUS" 2>/dev/null; then
    exit 0
  fi
  sleep 2
done
echo "solution: the reporter did not recover" >&2
cat "$STATUS" /var/log/ledger-reporter/ledger-reporter.log >&2 || true
exit 1

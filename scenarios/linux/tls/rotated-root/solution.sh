#!/usr/bin/env bash
# Reference fix: add the new root to the bundle, keep the old one.
set -euo pipefail

BUNDLE=/etc/phoenix-reporter/ca-bundle.pem
STATUS=/var/lib/phoenix-reporter/status/phoenix-reporter.status

cat "$BUNDLE" /etc/phoenix-reporter/incoming/ledger-root-ca-g2.pem > "$BUNDLE.new"
chmod 0644 "$BUNDLE.new"
mv "$BUNDLE.new" "$BUNDLE"

for _ in $(seq 1 15); do
  if grep -q '^phoenix-gateway=ok phoenix-archive=ok ' "$STATUS" 2>/dev/null; then
    exit 0
  fi
  sleep 2
done
echo "solution: the reporter did not recover" >&2
cat "$STATUS" /var/log/phoenix-reporter/phoenix-reporter.log >&2 || true
exit 1

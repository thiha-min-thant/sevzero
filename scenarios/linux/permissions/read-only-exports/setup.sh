#!/usr/bin/env bash
# Prepares the exports directory with three nightly exports, owner-only
# (group and other closed), and starts phoenix-reporter carrying the
# baseline (directory inode, every export's inode and checksum).
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

EXPORTS=/var/lib/ledger/exports

mkdir -p "$EXPORTS"
chmod 0750 "$EXPORTS"
for day in 07 08 09; do
  f="$EXPORTS/ledger-2026-12-$day.csv"
  printf 'id,account,amount\n1,acct-%s,%s.00\n2,acct-%s,%s.50\n3,acct-%s,%s.25\n' \
    "$day" "$day" "$((day + 1))" "$((day + 20))" "$((day + 2))" "$((day + 40))" > "$f"
  chmod 0640 "$f"
done

files=""
for f in "$EXPORTS"/*.csv; do
  files="$files $(basename "$f"):$(stat -c %i "$f"):$(sha256sum "$f" | awk '{print $1}')"
done

PHOENIX_REPORTER_INSTANCE="$SEV_NONCE" \
LEDGER_EXPORTS_INODE="$(stat -c %i "$EXPORTS")" \
LEDGER_EXPORTS_FILES="${files# }" \
  setsid /usr/local/lib/ledger/phoenix-reporter </dev/null >/dev/null 2>&1 &

for _ in $(seq 1 15); do
  if pgrep -f '^([^ ]*/)?bash /usr/local/lib/ledger/phoenix-reporter$' >/dev/null; then
    exit 0
  fi
  sleep 1
done
echo "setup: phoenix-reporter did not start" >&2
ps -ef --forest >&2 || true
exit 1

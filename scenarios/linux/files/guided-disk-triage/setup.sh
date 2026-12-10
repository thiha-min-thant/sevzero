#!/usr/bin/env bash
# Sets up linux/files/guided-disk-triage: seeds required ledger journal state,
# creates a 48 MiB runaway temporary spool file, and starts phoenix-ledgerd.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

STATUS_LOG=/var/lib/ledger/status.log
JOURNAL=/var/lib/ledger/journal/entries.db
RUNAWAY=/var/lib/ledger/spool/wren-export.tmp

session_tag=$(printf '%s:session' "$SEV_NONCE" | sha256sum | awk '{print $1}')
journal_tag=$(printf '%s:journal' "$SEV_NONCE" | sha256sum | awk '{print $1}')
spool_tag=$(printf '%s:spool' "$SEV_NONCE" | sha256sum | awk '{print $1}')
inst_tag=$(printf '%s:instance' "$SEV_NONCE" | sha256sum | awk '{print $1}')

printf '# ledger-session %s\n' "$session_tag" > "$STATUS_LOG"
chmod 0640 "$STATUS_LOG"

{
  printf '# ledger-journal %s\n' "$journal_tag"
  dd if=/dev/zero bs=1M count=2 status=none
} > "$JOURNAL"
chmod 0640 "$JOURNAL"

{
  printf '# ledger-spool %s\n' "$spool_tag"
  dd if=/dev/zero bs=1M count=48 status=none
} > "$RUNAWAY"
chmod 0640 "$RUNAWAY"

setsid nohup env LEDGER_INSTANCE="$inst_tag" /usr/local/lib/ledger/phoenix-ledgerd </dev/null >/dev/null 2>&1 &

for _ in $(seq 1 15); do
  if pgrep -f '^([^ ]*/)?(bash|sh|dash) /usr/local/lib/ledger/phoenix-ledgerd$' >/dev/null \
    && grep 'WARN phoenix-ledgerd paused:' "$STATUS_LOG" >/dev/null 2>&1; then
    exit 0
  fi
  sleep 1
done

echo "setup: phoenix-ledgerd did not enter paused state" >&2
ps -ef --forest >&2 || true
cat "$STATUS_LOG" >&2 || true
exit 1

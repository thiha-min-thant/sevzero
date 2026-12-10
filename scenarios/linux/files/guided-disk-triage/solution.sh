#!/usr/bin/env bash
# Reference solution for linux/files/guided-disk-triage.
set -euo pipefail

RUNAWAY=/var/lib/ledger/spool/wren-export.tmp
JOURNAL=/var/lib/ledger/journal/entries.db
STATUS_LOG=/var/lib/ledger/status.log

printf '%s\n' "$RUNAWAY" > /home/sev/consumer.path
printf '%s\n' "$JOURNAL" > /home/sev/keep.path

rm -f "$RUNAWAY"

for _ in $(seq 1 15); do
  if tail -n 3 "$STATUS_LOG" | grep 'INFO phoenix-ledgerd healthy:' >/dev/null 2>&1; then
    printf 'recovered\n' > /home/sev/triage.status
    exit 0
  fi
  sleep 1
done

echo "solution: phoenix-ledgerd did not log healthy status" >&2
exit 1

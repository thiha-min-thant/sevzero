#!/usr/bin/env bash
# Plants the incident: the export history with its oldest batch, then the
# exporter the way this morning's resilience drill runbook started it, and
# waits for the symptom the brief describes: batches failing to write.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
umask 022
EXPORT=/var/lib/ledger/export
LOG=/var/log/ledger/export.log

# The oldest batch on disk carries the session marker the check looks for.
{
  printf '# export-marker %s\n' "$SEV_NONCE"
  printf 'posting,account,amount,currency\n'
  for i in 1 2 3 4 5; do
    printf '%d,ACC-%d,%d.%02d,EUR\n' "$i" $((RANDOM % 900 + 100)) $((RANDOM % 5000)) $((RANDOM % 100))
  done
  printf 'end-of-batch\n'
} > "$EXPORT/batch-0000.csv"

# The drill runbook's way of starting the exporter, never undone.
LEDGER_INSTANCE="$SEV_NONCE" setsid fiu-run -x \
  -c 'enable_random name=posix/io/rw/write,probability=0.02,failinfo=5' \
  /usr/local/lib/ledger/phoenix-export </dev/null >>"$LOG" 2>&1 &

# The broken state is batches failing, not the kit being loaded: wait for
# two failures in the log or two holes in the batch numbering.
for _ in $(seq 1 60); do
  failed=$(grep -c ' FAIL: ' "$LOG" 2>/dev/null || true)
  files=0
  highest=0
  for f in "$EXPORT"/batch-[0-9][0-9][0-9][0-9].csv; do
    [ -e "$f" ] || continue
    files=$((files + 1))
    n=${f##*/batch-}
    n=$((10#${n%.csv}))
    if [ "$n" -gt "$highest" ]; then highest=$n; fi
  done
  if [ "${failed:-0}" -ge 2 ] || [ $((highest + 1 - files)) -ge 2 ]; then
    exit 0
  fi
  sleep 1
done
echo "setup: the exporter did not report two failed batches within 60s" >&2
{ tail -n 20 "$LOG"; ls -la "$EXPORT"; ps -eo pid,stat,nlwp,args; } 2>/dev/null >&2 || true
exit 1

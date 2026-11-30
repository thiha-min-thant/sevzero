#!/usr/bin/env bash
# Reference fix: stop the exporter the drill started (it carries the session
# marker in its environment), start the exporter the normal way with the
# launcher, and wait for consecutive clean batches. The kit, the exporter's
# code and the export history are left alone.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
LOG=/var/log/ledger/export.log

drill=""
for p in $(pgrep -f 'phoenix-export'); do
  if tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | grep -x "LEDGER_INSTANCE=$SEV_NONCE" >/dev/null; then
    drill="$drill $p"
  fi
done
if [ -z "$drill" ]; then
  echo "solution: no exporter carries the drill marker" >&2
  exit 1
fi
# shellcheck disable=SC2086
kill -TERM $drill 2>/dev/null || true
for _ in $(seq 1 10); do
  # shellcheck disable=SC2086
  if ! kill -0 $drill 2>/dev/null; then break; fi
  sleep 0.5
done
# shellcheck disable=SC2086
kill -KILL $drill 2>/dev/null || true
sleep 1

ok_before=$(grep -c ' ok$' "$LOG" || true)
failed_before=$(grep -c ' FAIL: ' "$LOG" || true)
/usr/local/lib/ledger/start-export

for _ in $(seq 1 60); do
  ok_now=$(grep -c ' ok$' "$LOG" || true)
  failed_now=$(grep -c ' FAIL: ' "$LOG" || true)
  if [ "$failed_now" -ne "$failed_before" ]; then
    echo "solution: a batch failed after the restart" >&2
    tail -n 5 "$LOG" >&2
    exit 1
  fi
  if [ $((ok_now - ok_before)) -ge 3 ]; then
    exit 0
  fi
  sleep 0.5
done
echo "solution: no three clean batches within 30s" >&2
tail -n 5 "$LOG" >&2
exit 1

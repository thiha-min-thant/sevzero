#!/usr/bin/env bash
# Reference solution for linux/process/guided-first-triage.
set -euo pipefail

burn_pid=$(pgrep -o -f /usr/local/lib/wren/wren-burn)
printf '%s\n' "$burn_pid" > /home/sev/runaway.pid

kill -TERM "$burn_pid"
for _ in $(seq 1 10); do
  if ! pgrep -f /usr/local/lib/wren/wren-burn >/dev/null; then
    break
  fi
  sleep 0.5
done

if pgrep -f /usr/local/lib/wren/wren-burn >/dev/null; then
  echo "solution: wren-burn did not exit" >&2
  exit 1
fi

if ! pgrep -f /usr/local/lib/ledger/phoenix-worker >/dev/null; then
  echo "solution: phoenix-worker is not running" >&2
  exit 1
fi

printf 'healthy\n' > /home/sev/triage.status

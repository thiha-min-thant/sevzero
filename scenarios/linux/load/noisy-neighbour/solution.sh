#!/usr/bin/env bash
# Reference fix: stop the harness first so it cannot relaunch the load,
# then stress-ng itself (the parent takes its workers down). ledger-api
# and the capacity team's files are left alone; the latency recovers on
# its own once the CPU is free.
set -euo pipefail

STATUS=/var/lib/ledger/status/api.status

pkill -TERM -f 'bash [^ ]*/ledger-soak' || true
pkill -TERM -x stress-ng || true
sleep 2
pkill -KILL -f 'bash [^ ]*/ledger-soak' 2>/dev/null || true
pkill -KILL -f '^stress-ng' 2>/dev/null || true
sleep 1

if pgrep -f '^stress-ng' >/dev/null || pgrep -f 'bash [^ ]*/ledger-soak' >/dev/null; then
  echo "solution: soak processes survived" >&2
  exit 1
fi

good=0
last=""
for _ in $(seq 1 60); do
  line=$(cat "$STATUS" 2>/dev/null || true)
  if [ "$line" != "$last" ] && [ "${line%% *}" = "ok" ]; then
    last=$line
    ratio=${line##* ratio=}
    ratio=${ratio%% *}
    if [ "$((10#${ratio/./}))" -le 25 ]; then good=$((good + 1)); else good=0; fi
    if [ "$good" -ge 3 ]; then break; fi
  fi
  sleep 0.5
done
if [ "$good" -lt 3 ]; then
  echo "solution: latency did not return to baseline within 30s: $last" >&2
  exit 1
fi

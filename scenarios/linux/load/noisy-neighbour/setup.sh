#!/usr/bin/env bash
# Plants the incident: phoenix-api measures its baseline on a quiet host,
# then the capacity team's soak runner is started the way it was left
# last night, and setup waits for the symptom the brief describes: the
# API reporting a latency several times its baseline.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
STATUS=/var/lib/ledger/status/api.status
LOG=/var/log/ledger/api.log

LEDGER_INSTANCE="$SEV_NONCE" setsid nohup /usr/local/lib/ledger/phoenix-api </dev/null >/dev/null 2>&1 &

for _ in $(seq 1 40); do
  if grep -qs '^ok .*baseline_ms=' "$STATUS"; then break; fi
  sleep 0.5
done
if ! grep -qs '^ok .*baseline_ms=' "$STATUS"; then
  echo "setup: phoenix-api did not report a baseline within 20s" >&2
  cat "$STATUS" "$LOG" 2>/dev/null >&2 || true
  exit 1
fi

setsid nohup /usr/local/lib/ledger/wren-soak </dev/null >/dev/null 2>&1 &

# The broken state is the symptom, not the stressor: wait for three
# consecutive samples at three times the baseline or worse.
slow=0
last=""
for _ in $(seq 1 120); do
  line=$(cat "$STATUS" 2>/dev/null || true)
  if [ "$line" != "$last" ] && [ "${line%% *}" = "ok" ]; then
    last=$line
    ratio=${line##* ratio=}
    ratio=${ratio%% *}
    if [ "$((10#${ratio/./}))" -ge 30 ]; then slow=$((slow + 1)); else slow=0; fi
    if [ "$slow" -ge 3 ]; then break; fi
  fi
  sleep 0.5
done
if [ "$slow" -lt 3 ]; then
  echo "setup: phoenix-api never reported the slowdown within 60s" >&2
  { cat "$STATUS"; tail -n 20 "$LOG"; ps -eo pid,stat,args --forest; } 2>/dev/null >&2 || true
  exit 1
fi

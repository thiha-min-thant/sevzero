#!/usr/bin/env bash
# Plants the incident: phoenix-api measures its baseline on a quiet host,
# then the hourly batch is started through ledger-batch, whose wrapper
# runs it at nice 0 with the open-files limit raised to the hard limit.
# Setup waits for the symptom: the API reporting several times its
# baseline latency while the batch runs.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
STATUS=/var/lib/ledger/status/api.status
LOG=/var/log/ledger/api.log

# Both services share the first allowed CPU, as on the real host.
cpu=$(taskset -pc $$ | sed 's/.*: //; s/[,-].*//')

LEDGER_INSTANCE="$SEV_NONCE" setsid nohup taskset -c "$cpu" /usr/local/lib/ledger/phoenix-api </dev/null >/dev/null 2>&1 &

for _ in $(seq 1 40); do
  if grep -s '^ok .*baseline_ms=' "$STATUS" >/dev/null; then break; fi
  sleep 0.5
done
if ! grep -s '^ok .*baseline_ms=' "$STATUS" >/dev/null; then
  echo "setup: phoenix-api did not report a baseline within 20s" >&2
  cat "$STATUS" "$LOG" 2>/dev/null >&2 || true
  exit 1
fi

if [ "$(ulimit -Hn)" != unlimited ] && [ "$(ulimit -Hn)" -le 4096 ]; then
  echo "setup: the hard open-files limit ($(ulimit -Hn)) is too low to plant the incident" >&2
  exit 1
fi

LEDGER_BATCH_GEN="$SEV_NONCE" setsid nohup /usr/local/bin/ledger-batch </dev/null >/dev/null 2>&1 &

# The broken state is the symptom: three consecutive samples at three
# times the baseline or worse.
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
  { cat "$STATUS"; tail -n 20 "$LOG"; ps -eo pid,ni,stat,args --forest; } 2>/dev/null >&2 || true
  exit 1
fi
if ! [ -s /var/lib/ledger/batch/report.out ]; then
  for _ in $(seq 1 20); do [ -s /var/lib/ledger/batch/report.out ] && break; sleep 0.5; done
fi

#!/usr/bin/env bash
# Reference fix: correct the wrapper (nice 15 and a bounded open-files
# limit), then stop the running batch and start it again through the
# wrapper so the new run is the reduced one. phoenix-api is left alone.
set -euo pipefail

WRAPPER=/usr/local/bin/ledger-batch
STATUS=/var/lib/ledger/status/api.status

sed -i 's/^nice=0$/nice=15/; s/^ulimit -Sn .*/ulimit -n 1024/' "$WRAPPER"

pkill -TERM -f '^([^ ]*/)?(bash|sh|dash) [^ ]*/wren-soak' || true
pkill -TERM -x stress-ng || true
sleep 2
pkill -KILL -f '^([^ ]*/)?(bash|sh|dash) [^ ]*/wren-soak' 2>/dev/null || true
pkill -KILL -x stress-ng 2>/dev/null || true

setsid nohup "$WRAPPER" </dev/null >/dev/null 2>&1 &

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

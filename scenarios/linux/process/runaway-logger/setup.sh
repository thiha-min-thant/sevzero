#!/usr/bin/env bash
# Plants the incident: a marker line the check looks for, some history so
# the log looks lived-in, and the supervised agent that keeps appending.
set -euo pipefail

LOG=/var/log/wren/agent.log
: "${SEV_NONCE:?SEV_NONCE must be set}"

umask 027
printf '# incident-marker %s\n' "$SEV_NONCE" > "$LOG"
chmod 0640 "$LOG"
chgrp adm "$LOG"

ts=$(date -u -d '-8 hours' +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%S.000Z)
for _ in $(seq 1 3000); do
  printf '%s DEBUG sample host=%s cpu=%d.%02d mem_mib=%d io_wait=%d.%03d queue=%d\n' \
    "$ts" "$(hostname)" $((RANDOM % 100)) $((RANDOM % 100)) $((RANDOM % 4096)) \
    $((RANDOM % 10)) $((RANDOM % 1000)) $((RANDOM % 64))
done >> "$LOG"

# Detach fully: new session, no stdio, so the exec that runs this script can
# end while the supervisor lives on under the container's init.
setsid nohup /usr/local/lib/wren/wren-supervise </dev/null >/dev/null 2>&1 &

sleep 2
if ! pgrep -f wren-agent >/dev/null; then
  echo "setup: wren-agent did not start" >&2
  exit 1
fi

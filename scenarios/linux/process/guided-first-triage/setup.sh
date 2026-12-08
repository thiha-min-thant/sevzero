#!/usr/bin/env bash
# Sets up linux/process/guided-first-triage: starts the healthy phoenix-worker
# and the runaway wren-burn worker, and records a nonce-bound hash of the
# runaway PID so Step 1 can be verified even after the worker is stopped.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

HEARTBEAT=/var/lib/ledger/heartbeat.log
HASH_FILE=/var/lib/ledger/.runaway.sha

printf '# ledger-session %s\n' "$SEV_NONCE" > "$HEARTBEAT"
chmod 0640 "$HEARTBEAT"

setsid nohup /usr/local/lib/ledger/phoenix-worker </dev/null >/dev/null 2>&1 &
setsid nohup /usr/local/lib/wren/wren-burn </dev/null >/dev/null 2>&1 &

sleep 2

if ! pgrep -f /usr/local/lib/ledger/phoenix-worker >/dev/null; then
  echo "setup: phoenix-worker did not start" >&2
  exit 1
fi

burn_pid=$(pgrep -o -f /usr/local/lib/wren/wren-burn || true)
if [ -z "$burn_pid" ]; then
  echo "setup: wren-burn did not start" >&2
  exit 1
fi

printf '%s:%s' "$SEV_NONCE" "$burn_pid" | sha256sum | awk '{print $1}' > "$HASH_FILE"
chmod 0644 "$HASH_FILE"

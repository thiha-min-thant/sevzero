#!/usr/bin/env bash
# Starts the audit writer, lets the log grow, then removes the log the way
# the incident did. The writer keeps the deleted file open.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

# No nohup here: it would make the writer ignore the SIGHUP it relies on.
LEDGER_INSTANCE="$SEV_NONCE" setsid /usr/local/lib/ledger/phoenix-audit </dev/null >/dev/null 2>&1 &

sleep 2
pid=$(pgrep -f phoenix-audit | head -n1)
if [ -z "$pid" ]; then
  echo "setup: phoenix-audit did not start" >&2
  exit 1
fi

rm -f /var/log/ledger/audit.log
sleep 1
if [ -z "$(find "/proc/$pid/fd" -lname '*(deleted)' 2>/dev/null)" ]; then
  echo "setup: expected phoenix-audit to hold the deleted log open" >&2
  exit 1
fi

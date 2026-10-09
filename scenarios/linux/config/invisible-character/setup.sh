#!/usr/bin/env bash
# Writes the settings file the way the laptop edit left it, then starts
# the worker and waits for it to complain.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

printf '# phoenix-worker settings\r\nQUEUE_HOST=localhost\r\nQUEUE_PORT=5672\r\nWORKERS=4\r\n' > /etc/ledger/worker.env
chmod 0640 /etc/ledger/worker.env

LEDGER_INSTANCE="$SEV_NONCE" setsid nohup /usr/local/lib/ledger/phoenix-worker </dev/null >/dev/null 2>&1 &

for _ in $(seq 1 15); do
  if grep -q 'cannot resolve queue host' /var/log/ledger/worker.log 2>/dev/null; then
    exit 0
  fi
  sleep 1
done
echo "setup: phoenix-worker did not report the resolution failure" >&2
exit 1

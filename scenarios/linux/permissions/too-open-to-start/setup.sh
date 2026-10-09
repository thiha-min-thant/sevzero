#!/usr/bin/env bash
# Starts the API and waits until it has logged why it will not start.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

LEDGER_INSTANCE="$SEV_NONCE" setsid nohup /usr/local/lib/ledger/phoenix-api </dev/null >/dev/null 2>&1 &

for _ in $(seq 1 15); do
  if grep -q 'readable by others' /var/log/ledger/api.log 2>/dev/null; then
    exit 0
  fi
  sleep 1
done
echo "setup: phoenix-api did not report the permission problem" >&2
exit 1

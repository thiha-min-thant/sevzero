#!/usr/bin/env bash
# Reference fix: make the credentials file readable by its owner only.
set -euo pipefail

chmod 600 /etc/ledger/credentials.ini

for _ in $(seq 1 15); do
  if [ -f /var/lib/ledger/status/api.status ]; then
    exit 0
  fi
  sleep 1
done
echo "solution: phoenix-api did not start" >&2
exit 1

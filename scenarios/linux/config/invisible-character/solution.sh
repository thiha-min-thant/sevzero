#!/usr/bin/env bash
# Reference fix: strip the carriage returns in place.
set -euo pipefail

sed -i 's/\r$//' /etc/ledger/worker.env

for _ in $(seq 1 15); do
  if [ -f /var/lib/ledger/status/worker.status ]; then
    exit 0
  fi
  sleep 1
done
echo "solution: the worker did not recover" >&2
exit 1

#!/usr/bin/env bash
# Reference fix: restore the Debian default order for host lookups.
set -euo pipefail

sed -i 's/^hosts:.*/hosts: files dns/' /etc/nsswitch.conf

for _ in $(seq 1 15); do
  if grep -q '^ok 127.0.0.1 ' /var/lib/ledger/status/api.status 2>/dev/null; then
    exit 0
  fi
  sleep 1
done
echo "solution: phoenix-api did not recover" >&2
exit 1

#!/usr/bin/env bash
# Reference solution for linux/files/build-config-links.
set -euo pipefail

ln /var/lib/ledger/shared/routing.table /etc/ledger/releases/v1.5/routing.table
ln -sfn /etc/ledger/releases/v1.5 /etc/ledger/current

gw_pid=$(pgrep -f '^([^ ]*/)?bash /usr/local/lib/ledger/phoenix-gateway$')
kill -HUP "$gw_pid"

for _ in $(seq 1 15); do
  if grep -x 'release=v1.5' /var/lib/ledger/status/gateway.status >/dev/null 2>&1; then
    exit 0
  fi
  sleep 1
done

echo "solution: phoenix-gateway did not reload v1.5 in time" >&2
exit 1

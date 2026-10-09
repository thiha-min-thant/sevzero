#!/usr/bin/env bash
# Pins ledger-db in /etc/hosts as the runbook says, points the resolver at
# the (absent) local stub so DNS fails fast, and starts the API.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

printf 'nameserver 127.0.0.1\n' > /etc/resolv.conf
if ! grep -q 'ledger-db' /etc/hosts; then
  printf '127.0.0.1\tledger-db\n' >> /etc/hosts
fi

LEDGER_INSTANCE="$SEV_NONCE" setsid nohup /usr/local/lib/ledger/phoenix-api </dev/null >/dev/null 2>&1 &

for _ in $(seq 1 15); do
  if grep -q 'cannot resolve ledger-db' /var/log/ledger/api.log 2>/dev/null; then
    exit 0
  fi
  sleep 1
done
echo "setup: phoenix-api did not report the resolution failure" >&2
cat /var/log/ledger/api.log >&2 || true
exit 1

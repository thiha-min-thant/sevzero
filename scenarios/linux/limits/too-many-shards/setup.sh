#!/usr/bin/env bash
# Creates the shards and starts the daemon the way the host does.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

for i in $(seq -w 1 120); do
  : > "/var/lib/ledger/shards/shard-$i.dat"
done

LEDGER_INSTANCE="$SEV_NONCE" setsid nohup /usr/local/lib/ledger/start-shardd </dev/null >/dev/null 2>&1 &

for _ in $(seq 1 15); do
  if grep -q 'Too many open files' /var/log/ledger/shardd.log 2>/dev/null; then
    exit 0
  fi
  sleep 1
done
echo "setup: phoenix-shardd did not report EMFILE" >&2
cat /var/log/ledger/shardd.log >&2 || true
exit 1

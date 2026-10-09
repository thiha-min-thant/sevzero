#!/usr/bin/env bash
# Reference fix: take the drill's toxic off the settle-core proxy with the
# tool's own interface and wait for settlements to flow. The server, both
# proxies and phoenix-api are left exactly as they were.
set -euo pipefail

STATUS=/var/lib/ledger/status/api.status
cli() { timeout 5 toxiproxy-cli --host http://127.0.0.1:8474 "$@"; }

cli toxic remove -n drill-latency settle-core

streak=0
last=""
for _ in $(seq 1 30); do
  line=$(cat "$STATUS" 2>/dev/null || true)
  if [ "$line" != "$last" ] && [[ "$line" == ok\ * ]]; then
    streak=$((streak + 1))
    last=$line
  elif [[ "$line" != ok\ * ]]; then
    streak=0
  fi
  if [ "$streak" -ge 3 ]; then
    exit 0
  fi
  sleep 1
done
echo "solution: settlements did not recover" >&2
tail -n 5 /var/log/ledger/api.log >&2 || true
exit 1

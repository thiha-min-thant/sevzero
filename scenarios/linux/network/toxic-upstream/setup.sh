#!/usr/bin/env bash
# Brings up the host as the resilience team left it after last night's
# drill: settle-core, their toxiproxy with both proxies and the toxic that
# was never taken off, and phoenix-api in front of it. Waits for the symptom.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
LOG=/var/log/ledger/api.log
SERVER_LOG=/var/log/toxiproxy/server.log
umask 027
cli() { timeout 5 toxiproxy-cli --host http://127.0.0.1:8474 "$@"; }

setsid /usr/local/lib/settle/settle-core </dev/null >/dev/null 2>&1 &

RESILIENCE_INSTANCE="$SEV_NONCE" setsid toxiproxy-server -host 127.0.0.1 -port 8474 \
  </dev/null >>"$SERVER_LOG" 2>&1 &
for _ in $(seq 1 50); do
  if cli list >/dev/null 2>&1; then
    break
  fi
  sleep 0.2
done
if ! cli list >/dev/null 2>&1; then
  echo "setup: the toxiproxy API on 127.0.0.1:8474 did not come up" >&2
  cat "$SERVER_LOG" >&2 || true
  exit 1
fi
cli create -l 127.0.0.1:7001 -u 127.0.0.1:7101 settle-core
cli create -l 127.0.0.1:7002 -u 127.0.0.1:7102 audit-feed
cli toxic add -t latency -a latency=3000 -a jitter=200 -n drill-latency settle-core

LEDGER_INSTANCE="$SEV_NONCE" SETTLE_ADDR=127.0.0.1:7001 \
  setsid /usr/local/lib/ledger/phoenix-api </dev/null >/dev/null 2>&1 &

# The broken state is settlements timing out, not the toxic being present.
for _ in $(seq 1 40); do
  if [ "$(tail -n 2 "$LOG" 2>/dev/null | grep -c 'timeout after 2000ms')" -eq 2 ]; then
    exit 0
  fi
  sleep 1
done
echo "setup: phoenix-api did not report two consecutive settlement timeouts" >&2
cli list >&2 || true
ss -ltnp >&2 || true
cat "$LOG" >&2 || true
exit 1

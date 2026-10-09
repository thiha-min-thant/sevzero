#!/usr/bin/env bash
# Plants the flag for linux/network/port-nobody-wrote-down: starts
# ledger-admin on a port chosen now, with this morning's receipt-id in its
# environment (encoded, as the host's launcher passes it), and waits until
# the endpoint answers on loopback. Nothing on disk names the port.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_ID:?SEV_SCENARIO_ID must be set}"

flag_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$SEV_NONCE" "$SEV_SCENARIO_ID" | sha256sum)
  else
    digest=$(printf '%s:%s' "$SEV_NONCE" "$SEV_SCENARIO_ID" | shasum -a 256)
  fi
  printf 'sev{%s}' "${digest:0:16}"
}

port=$(( 20000 + RANDOM % 20000 ))
receipt=$(printf '%s' "$(flag_of)" | base64 -w0)

LEDGER_ADMIN_INSTANCE="$SEV_NONCE" LEDGER_ADMIN_RECEIPT="$receipt" \
  setsid nohup /usr/local/lib/ledger-admin/ledger-admin "$port" </dev/null >/dev/null 2>&1 &

for _ in $(seq 1 20); do
  if [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:$port/healthz" || true)" = "200" ]; then
    exit 0
  fi
  sleep 1
done
echo "setup: ledger-admin never answered on 127.0.0.1:$port" >&2
ps -ef --forest >&2 || true
ss -ltnp >&2 || true
exit 1

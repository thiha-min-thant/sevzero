#!/usr/bin/env bash
# Reference fix: install the staged renewal (full chain and key) where the
# launcher reads it, key readable by its owner alone, and restart the
# gateway through its launcher.
set -euo pipefail

TLS=/etc/phoenix-gateway/tls
STAGED=/var/lib/wren-certd/staged
STATUS=/var/lib/phoenix-reporter/status/phoenix-reporter.status

install -m 0644 "$STAGED/server.pem" "$TLS/server.pem"
install -m 0600 "$STAGED/server.key" "$TLS/server.key"

pid=$(pgrep -f 'socat openssl-listen:8443' | head -n1)
kill "$pid"
sleep 1
PHOENIX_GATEWAY_INSTANCE=restarted setsid nohup /usr/local/lib/phoenix-gateway/phoenix-gateway </dev/null >/dev/null 2>&1 &

for _ in $(seq 1 15); do
  if grep -q '^ok ' "$STATUS" 2>/dev/null; then
    exit 0
  fi
  sleep 2
done
echo "solution: the reporter did not recover" >&2
cat /var/log/phoenix-reporter/phoenix-reporter.log >&2 || true
exit 1

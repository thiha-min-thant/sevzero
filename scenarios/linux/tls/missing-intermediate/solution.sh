#!/usr/bin/env bash
# Reference fix: serve the leaf followed by the issuing CA's certificate,
# and restart the gateway through its launcher so it reads the new file.
set -euo pipefail

TLS=/etc/phoenix-gateway/tls
STATUS=/var/lib/phoenix-reporter/status/phoenix-reporter.status

cat "$TLS/server.pem" "$TLS/issuing-ca.pem" > "$TLS/server.pem.new"
mv "$TLS/server.pem.new" "$TLS/server.pem"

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

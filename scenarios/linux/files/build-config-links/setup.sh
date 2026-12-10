#!/usr/bin/env bash
# Prepares v1.4 (active via /etc/ledger/current) and v1.5 (staged) plus the
# shared routing table, then starts phoenix-gateway with baseline hashes.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

TAG="${SEV_NONCE:0:8}"
V14=/etc/ledger/releases/v1.4
V15=/etc/ledger/releases/v1.5
SHARED=/var/lib/ledger/shared/routing.table
CURRENT=/etc/ledger/current
STATUS=/var/lib/ledger/status/gateway.status

cat > "$V14/gateway.conf" <<EOF
# phoenix-gateway release v1.4
RELEASE=v1.4
LISTEN_PORT=8443
SESSION_TAG=${TAG}-v14
EOF

cat > "$V15/gateway.conf" <<EOF
# phoenix-gateway release v1.5
RELEASE=v1.5
LISTEN_PORT=8443
SESSION_TAG=${TAG}-v15
EOF

cat > "$SHARED" <<EOF
# Ledger shared routing table (session ${TAG})
/v1/postings  phoenix-api:8080
/v1/reports   phoenix-reporter:8081
/healthz      phoenix-api:8080
EOF
chmod 0644 "$SHARED"

ln "$SHARED" "$V14/routing.table"
ln -sfn "$V14" "$CURRENT"

v14_sha=$(sha256sum "$V14/gateway.conf" | awk '{print $1}')
v15_sha=$(sha256sum "$V15/gateway.conf" | awk '{print $1}')
routing_sha=$(sha256sum "$SHARED" | awk '{print $1}')
routing_inode=$(stat -c %i "$SHARED")

PHOENIX_GW_INSTANCE="$SEV_NONCE" \
LEDGER_V14_SHA="$v14_sha" \
LEDGER_V15_SHA="$v15_sha" \
LEDGER_ROUTING_SHA="$routing_sha" \
LEDGER_ROUTING_INODE="$routing_inode" \
  setsid /usr/local/lib/ledger/phoenix-gateway </dev/null >/dev/null 2>&1 &

ready=0
for _ in $(seq 1 15); do
  if [ -f "$STATUS" ] && grep -x 'release=v1.4' "$STATUS" >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 1
done
if [ "$ready" -ne 1 ]; then
  echo "setup: phoenix-gateway did not reach healthy v1.4 status" >&2
  ps -ef --forest >&2 || true
  cat "$STATUS" >&2 || true
  exit 1
fi

#!/usr/bin/env bash
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

instance_of() {
  printf '%s:linux/files/fix-broken-symlinks' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)
V20=/etc/ledger/releases/v2.0
ACTIVE=/etc/ledger/active

mkdir -p "$V20" "$ACTIVE"
rm -rf /etc/ledger/releases/v1.9

cat > "$V20/api.conf" <<EOF
SERVICE=phoenix-api
RELEASE=v2.0
PORT=8080
INSTANCE=${INST}
EOF

cat > "$V20/worker.conf" <<EOF
SERVICE=phoenix-worker
RELEASE=v2.0
CONCURRENCY=4
INSTANCE=${INST}
EOF

cat > "$V20/logging.conf" <<EOF
LOG_LEVEL=info
RELEASE=v2.0
FORMAT=json
INSTANCE=${INST}
EOF

chmod 0644 "$V20/api.conf" "$V20/worker.conf" "$V20/logging.conf"

# Two dangling symlinks (pointing to retired v1.9) and one intact symlink.
ln -sfn /etc/ledger/releases/v1.9/api.conf "$ACTIVE/api.conf"
ln -sfn /etc/ledger/releases/v1.9/worker.conf "$ACTIVE/worker.conf"
ln -sfn "$V20/logging.conf" "$ACTIVE/logging.conf"

if [[ -e "$ACTIVE/api.conf" || -e "$ACTIVE/worker.conf" || ! -e "$ACTIVE/logging.conf" ]]; then
  echo "setup: unexpected symlink state under $ACTIVE" >&2
  ls -la "$ACTIVE" >&2
  exit 1
fi

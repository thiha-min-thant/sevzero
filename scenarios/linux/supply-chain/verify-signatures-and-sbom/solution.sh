#!/usr/bin/env bash
# Reference solution for linux/supply-chain/verify-signatures-and-sbom.
# Used only by sev validate.
set -euo pipefail

STAGING=/srv/ledger/staging
APPROVED=/srv/ledger/approved
PUB=/srv/ledger/pki/cosign.pub

for tarfile in "$STAGING"/*.tar; do
  sig="${tarfile}.sig"
  if [ -f "$sig" ] && /usr/local/bin/cosign verify-blob \
       --key "$PUB" \
       --private-infrastructure \
       --signature "$sig" \
       "$tarfile" >/dev/null 2>&1; then
    install -m 0644 "$tarfile" "$APPROVED/$(basename "$tarfile")"
  fi
done

cache=$(mktemp -d)
trap 'rm -rf "$cache"' EXIT
/usr/local/bin/trivy fs \
  --quiet \
  --cache-dir "$cache" \
  --format spdx-json \
  --output "$APPROVED/phoenix-app.spdx.json" \
  /srv/ledger/app
chmod 0644 "$APPROVED/phoenix-app.spdx.json"

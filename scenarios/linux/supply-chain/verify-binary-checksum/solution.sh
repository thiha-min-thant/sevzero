#!/usr/bin/env bash
# Reference solution for linux/supply-chain/verify-binary-checksum.
# Used only by sev validate.
set -euo pipefail

BIN_DIR=/opt/ledger/bin
SUMS=/opt/ledger/release/SHA256SUMS
ARCHIVE=/var/lib/ledger/releases/ledger-tools.tar.gz

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

tar -C "$tmp" -xzf "$ARCHIVE" wren-ctl
(cd "$tmp" && grep '  wren-ctl$' "$SUMS" | sha256sum -c - >/dev/null)

install -m 0755 "$tmp/wren-ctl" "$BIN_DIR/wren-ctl"
(cd "$BIN_DIR" && sha256sum -c "$SUMS" >/dev/null)

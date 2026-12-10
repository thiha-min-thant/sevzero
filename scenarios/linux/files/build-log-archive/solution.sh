#!/usr/bin/env bash
# Reference solution for linux/files/build-log-archive.
set -euo pipefail

LOG_ROOT=/var/log/phoenix
BUNDLES=/var/lib/ledger/bundles

find "$LOG_ROOT" -type f -name '*.log' -printf '%P\n' \
  | LC_ALL=C sort \
  | tar -czf "$BUNDLES/phoenix-logs.tar.gz" -C "$LOG_ROOT" -T -
chmod 0640 "$BUNDLES/phoenix-logs.tar.gz"

find "$LOG_ROOT" -type f -name '*.log' -exec grep -h 'ERROR' {} + \
  | LC_ALL=C sort > "$BUNDLES/errors.txt"
chmod 0640 "$BUNDLES/errors.txt"

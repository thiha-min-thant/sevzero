#!/usr/bin/env bash
# Reference fix for __ID__: the fix a reviewer would sign off on, using the
# tool's own interface where that is the natural way. Used only by
# sev validate; never copied into the environment.
set -euo pipefail

# TODO: the fix.

# Wait for the service to report ok again.
STATUS=/var/lib/__SVC__/status/__SVC__.status
for _ in $(seq 1 15); do
  if grep -q '^ok ' "$STATUS" 2>/dev/null; then
    exit 0
  fi
  sleep 2
done
echo "solution: __SVC__ did not recover" >&2
exit 1

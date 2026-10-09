#!/usr/bin/env bash
# Reference capture for linux/process/gone-but-not-forgotten: finds the run,
# the deleted checkpoint it still holds open, and the token on its first
# line. Prints the flag as the last line; sev validate hands it to check.sh.
set -euo pipefail

pid=$(pgrep -f /usr/local/lib/phoenix-reconcile/phoenix-reconcile | head -n1)
fd=$(find "/proc/$pid/fd" -lname '*checkpoint (deleted)' | head -n1)
if [ -z "$fd" ]; then
  echo "solution: no deleted checkpoint held open by pid $pid" >&2
  ls -l "/proc/$pid/fd" >&2 || true
  exit 1
fi
flag=$(head -n1 "$fd" | sed -n 's/^resume-token=//p')
if [ -z "$flag" ]; then
  echo "solution: the checkpoint's first line carries no token" >&2
  exit 1
fi
echo "$flag"

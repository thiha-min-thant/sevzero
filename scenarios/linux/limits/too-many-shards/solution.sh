#!/usr/bin/env bash
# Reference fix: raise the running process's soft limit. If the hard limit
# is too low for that, fix the start script and restart instead.
set -euo pipefail

pid=$(pgrep -f ledger/phoenix-shardd | head -n1)
if ! prlimit --pid "$pid" --nofile=4096:4096 2>/dev/null; then
  sed -i 's/^ulimit -Sn 64$/ulimit -Sn 4096/' /usr/local/lib/ledger/start-shardd
  kill "$pid"
  sleep 1
  setsid nohup /usr/local/lib/ledger/start-shardd </dev/null >/dev/null 2>&1 &
fi

for _ in $(seq 1 20); do
  if grep -q '^ok 120/120 ' /var/lib/ledger/status/shardd.status 2>/dev/null; then
    exit 0
  fi
  sleep 1
done
echo "solution: phoenix-shardd did not recover" >&2
exit 1

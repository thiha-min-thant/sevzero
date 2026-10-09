#!/usr/bin/env bash
# Grades linux/limits/too-many-shards. Exit 0 pass, 1 fail.
set -uo pipefail

STATUS=/var/lib/ledger/status/shardd.status
SHARDS=/var/lib/ledger/shards

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

pid=$(pgrep -f ledger/phoenix-shardd | head -n1)
if [ -z "$pid" ]; then
  say_fail "phoenix-shardd is not running"
else
  limit=$(awk '/Max open files/ {print $4}' "/proc/$pid/limits")
  if [ "${limit:-0}" -lt 256 ] 2>/dev/null; then
    say_fail "phoenix-shardd still runs with an open-files limit ($limit) too small for its shards"
  fi
fi

count=$(find "$SHARDS" -name 'shard-*.dat' | wc -l | tr -d ' ')
if [ "$count" -ne 120 ]; then
  say_fail "found $count shard files, expected 120; the data must stay"
fi
if ! grep -q 'Too many open files' /usr/local/lib/ledger/phoenix-shardd; then
  say_fail "the daemon was modified; fix its limits instead"
fi

ok=0
for _ in $(seq 1 5); do
  if [ -f "$STATUS" ]; then
    stamp=$(cut -d' ' -f3 "$STATUS")
    if [ $(( $(date +%s) - stamp )) -le 10 ] && grep -q '^ok 120/120 ' "$STATUS"; then
      ok=1
      break
    fi
  fi
  sleep 2
done
if [ "$ok" -ne 1 ]; then
  say_fail "phoenix-shardd is still not serving all 120 shards (see /var/log/ledger/shardd.log)"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-shardd holds all 120 shards open under a sane limit"

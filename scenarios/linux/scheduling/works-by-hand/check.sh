#!/usr/bin/env bash
# Grades linux/scheduling/works-by-hand. Exit 0 pass, 1 fail.
set -uo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
LOG=/var/log/tickd/tickd.log
JOB=/etc/tickd/jobs.d/phoenix-snapshot.job
SNAPS=/var/lib/ledger/snapshots

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

running=0
for p in $(pgrep -f /usr/local/lib/tickd/tickd); do
  if tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | grep -x "TICKD_INSTANCE=$SEV_NONCE" >/dev/null; then
    running=1
  fi
done
if [ "$running" -ne 1 ]; then
  say_fail "the original tickd is not running; it had to stay up for the other teams' jobs"
fi

if [ ! -f "$JOB" ]; then
  say_fail "$JOB is missing; the job must stay scheduled"
else
  if ! grep -q '^every=10$' "$JOB"; then
    say_fail "the job no longer runs every 10 seconds"
  fi
  if ! grep -q '^run=.*phoenix-snapshot' "$JOB"; then
    say_fail "the job no longer runs phoenix-snapshot"
  fi
fi

# Give the scheduler one full interval to show a fresh result.
ok=0
for _ in $(seq 1 8); do
  last=$(grep 'job=phoenix-snapshot ' "$LOG" 2>/dev/null | tail -n1)
  if [ -n "$last" ]; then
    ts=$(printf '%s' "$last" | cut -d' ' -f1)
    age=$(( $(date +%s) - $(date -d "$ts" +%s) ))
    if [ "$age" -le 15 ] && printf '%s' "$last" | grep ' exit=0 ' >/dev/null; then
      ok=1
      break
    fi
  fi
  sleep 2
done
if [ "$ok" -ne 1 ]; then
  say_fail "the scheduled phoenix-snapshot run is still failing or not happening (see $LOG)"
fi

fresh=$(find "$SNAPS" -name 'snap-*.txt' -newermt '-30 seconds' 2>/dev/null | head -n1)
if [ -z "$fresh" ]; then
  say_fail "no snapshot newer than 30 seconds in $SNAPS"
elif ! head -n1 "$fresh" | grep '^phoenix-snapshot v1$' >/dev/null; then
  say_fail "the newest snapshot was not written by phoenix-snapshot"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: tickd runs phoenix-snapshot successfully and fresh snapshots are arriving"

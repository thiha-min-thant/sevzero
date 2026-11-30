#!/usr/bin/env bash
# Grades linux/disk/phantom-space. Exit 0 pass, 1 fail.
set -uo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
LOG=/var/log/ledger/audit.log

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# The original writer carries the session marker in its environment; a
# restarted one would not.
pid=""
for p in $(pgrep -f phoenix-audit); do
  if tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | grep -x "LEDGER_INSTANCE=$SEV_NONCE" >/dev/null; then
    pid=$p
    break
  fi
done
if [ -z "$pid" ]; then
  say_fail "the original phoenix-audit process is gone; it had to keep running without a restart"
else
  deleted=$(find "/proc/$pid/fd" -lname '*(deleted)' 2>/dev/null | wc -l | tr -d ' ')
  if [ "$deleted" -ne 0 ]; then
    say_fail "phoenix-audit still holds $deleted deleted file(s) open, so that space is not freed"
  fi
fi

if [ ! -f "$LOG" ]; then
  say_fail "$LOG does not exist; new audit records have nowhere to go"
else
  size1=$(stat -c %s "$LOG")
  sleep 2
  size2=$(stat -c %s "$LOG")
  if [ "$size2" -le "$size1" ]; then
    say_fail "$LOG is not receiving new records"
  fi
  mode=$(stat -c %a "$LOG")
  case "$mode" in
    640|600|660|620|400|440) ;;
    *) say_fail "$LOG has mode $mode; the audit trail must not be readable by everyone" ;;
  esac
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the deleted file is released and audit records are landing in $LOG again"

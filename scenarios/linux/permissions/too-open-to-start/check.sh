#!/usr/bin/env bash
# Grades linux/permissions/too-open-to-start. Exit 0 pass, 1 fail.
set -uo pipefail

CREDS=/etc/ledger/credentials.ini
STATUS=/var/lib/ledger/status/api.status

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

if [ ! -f "$CREDS" ]; then
  say_fail "$CREDS is missing; the API needs it"
else
  mode=$(stat -c %a "$CREDS")
  case "$mode" in
    600|400) ;;
    *) say_fail "$CREDS has mode $mode; it must be readable by its owner only" ;;
  esac
  if [ "$(stat -c %U "$CREDS")" != "sev" ]; then
    say_fail "$CREDS is no longer owned by sev"
  fi
  for key in '^\[database\]' '^user=' '^password='; do
    if ! grep -q "$key" "$CREDS"; then
      say_fail "$CREDS lost its $key entry; the content had to stay"
    fi
  done
fi
if ! grep -q 'readable by others' /usr/local/lib/ledger/phoenix-api; then
  say_fail "the application was modified; fix the file, not the check"
fi

ok=0
for _ in $(seq 1 5); do
  if [ -f "$STATUS" ]; then
    stamp=$(cut -d' ' -f2 "$STATUS")
    if [ $(( $(date +%s) - stamp )) -le 10 ]; then
      ok=1
      break
    fi
  fi
  sleep 2
done
if [ "$ok" -ne 1 ]; then
  say_fail "phoenix-api still refuses to start (see /var/log/ledger/api.log)"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the credentials file is owner-only and the API is serving"

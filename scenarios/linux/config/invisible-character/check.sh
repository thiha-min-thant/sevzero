#!/usr/bin/env bash
# Grades linux/config/invisible-character. Exit 0 pass, 1 fail.
set -uo pipefail

ENV_FILE=/etc/ledger/worker.env
STATUS=/var/lib/ledger/status/worker.status

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

if [ ! -f "$ENV_FILE" ]; then
  say_fail "$ENV_FILE is missing; the worker needs its settings"
else
  if [ "$(grep -c $'\r' "$ENV_FILE")" -ne 0 ]; then
    say_fail "$ENV_FILE still contains carriage returns"
  fi
  if ! grep -qx 'QUEUE_HOST=localhost' "$ENV_FILE"; then
    say_fail "QUEUE_HOST must stay localhost"
  fi
  if ! grep -qx 'QUEUE_PORT=5672' "$ENV_FILE" || ! grep -qx 'WORKERS=4' "$ENV_FILE"; then
    say_fail "the other settings in $ENV_FILE were changed or lost"
  fi
fi
if ! grep -q 'worker.env' /usr/local/lib/ledger/phoenix-worker; then
  say_fail "the application was modified; fix the settings file instead"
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
  say_fail "the worker still cannot resolve its queue host (see /var/log/ledger/worker.log)"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the settings file is clean and the worker is connected"

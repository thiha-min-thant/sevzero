#!/bin/sh
set -eu

if [ "${1:-}" = "--handle" ]; then
  while IFS= read -r line; do
    line=$(printf '%s' "$line" | tr -d '\r')
    [ -z "$line" ] && break
  done
  body="${LEDGER_SERVICE:-unset} 1.4.0"
  len=$(printf '%s\n' "$body" | wc -c | tr -d ' ')
  printf 'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %s\r\nConnection: close\r\n\r\n%s\n' "$len" "$body"
  exit 0
fi

nc -lk -p 8080 -e "$0" --handle &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; exit 0' TERM INT
wait "$pid"

#!/usr/bin/env bash
# Reference capture for linux/tls/served-not-stored: read the certificate the
# listener presents, not the one on disk, and take the ticket from its
# subject. Prints the flag as the last line; sev validate hands it to check.sh.
set -euo pipefail

subject=$(echo | timeout 10 openssl s_client -connect 127.0.0.1:8443 -servername phoenix-gateway.internal 2>/dev/null \
  | openssl x509 -noout -subject)
flag=$(printf '%s\n' "$subject" | sed -n 's/.*game-day ticket \(sev{[0-9a-f]*}\).*/\1/p')
if [ -z "$flag" ]; then
  echo "solution: no ticket in the served subject: $subject" >&2
  exit 1
fi
echo "$flag"

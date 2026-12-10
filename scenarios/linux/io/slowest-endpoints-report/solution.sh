#!/usr/bin/env bash
# Reference solution for linux/io/slowest-endpoints-report.
set -euo pipefail

LOG_ROOT=/var/log/phoenix
REPORT=/var/lib/ledger/reports/slowest.txt

{
  printf 'endpoint count p50_ms\n'
  zcat -f "$LOG_ROOT"/access.log* \
    | awk 'NF == 6 && $2 == "phoenix-api" && $4 ~ /^\// && $5 ~ /^[0-9]{3}$/ && $6 ~ /^[1-9][0-9]*$/ { print $4, $6 }' \
    | LC_ALL=C sort -k1,1 -k2,2n \
    | awk '
        function flush_ep() {
          if (n > 0) {
            print ep, n, vals[int((n + 1) / 2)]
          }
        }
        $1 != ep {
          flush_ep()
          ep = $1
          n = 0
        }
        {
          n++
          vals[n] = $2
        }
        END { flush_ep() }
      ' \
    | LC_ALL=C sort -k3,3nr -k1,1 \
    | head -n 5
} > "$REPORT"

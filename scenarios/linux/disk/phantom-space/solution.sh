#!/usr/bin/env bash
# Reference fix: ask the writer to reopen its log. No restart.
set -euo pipefail

pid=$(pgrep -f phoenix-audit | head -n1)
kill -HUP "$pid"
sleep 2
test -f /var/log/ledger/audit.log

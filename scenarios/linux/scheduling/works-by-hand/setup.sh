#!/usr/bin/env bash
# Starts tickd and waits until it has reported the failing job.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

TICKD_INSTANCE="$SEV_NONCE" setsid nohup /usr/local/lib/tickd/tickd </dev/null >/dev/null 2>&1 &

for _ in $(seq 1 20); do
  if grep -q 'job=phoenix-snapshot exit=127' /var/log/tickd/tickd.log 2>/dev/null; then
    exit 0
  fi
  sleep 1
done
echo "setup: tickd did not report the failing job" >&2
cat /var/log/tickd/tickd.log >&2 || true
exit 1

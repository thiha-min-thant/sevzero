#!/usr/bin/env bash
# Reference fix: use the command's full path in the job file. tickd picks
# the change up on its next tick.
set -euo pipefail

sed -i 's#^run=phoenix-snapshot #run=/usr/local/bin/phoenix-snapshot #' /etc/tickd/jobs.d/phoenix-snapshot.job

for _ in $(seq 1 15); do
  if grep 'job=phoenix-snapshot ' /var/log/tickd/tickd.log | tail -n1 | grep ' exit=0 ' >/dev/null; then
    exit 0
  fi
  sleep 1
done
echo "solution: the job did not succeed in time" >&2
exit 1

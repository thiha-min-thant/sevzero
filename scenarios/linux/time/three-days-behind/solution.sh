#!/usr/bin/env bash
# Reference fix: take QA's time-travel settings out of the file signer-run
# sources, then end the running signer so its supervisor starts a clean one
# from the corrected file. The supervisor, the issuer and the kit itself
# are left alone.
set -euo pipefail

ENV_FILE=/etc/ledger/signer.env
STATUS=/var/lib/ledger/status/signer.status

sed -i -E '/^(LD_PRELOAD|FAKETIME|DONT_FAKE_MONOTONIC)=/d; /^# QA-2291/d' "$ENV_FILE"
pkill -TERM -f 'bash [^ ]*/phoenix-signer$' || true

good=0
last=""
for _ in $(seq 1 60); do
  line=$(cat "$STATUS" 2>/dev/null || true)
  if [ -n "$line" ] && [ "$line" != "$last" ]; then
    last=$line
    clock=$(printf '%s' "$line" | sed -n 's/.*signer_clock=\([0-9]*\).*/\1/p')
    skew=$(( ${clock:-0} - $(date +%s) ))
    if [ "${line%% *}" = ok ] && [ "${skew#-}" -le 5 ]; then good=$((good + 1)); else good=0; fi
    if [ "$good" -ge 2 ]; then exit 0; fi
  fi
  sleep 0.5
done
echo "solution: the signer did not come back on the host clock: '$last'" >&2
tail -n 5 /var/log/ledger/signer.log >&2 || true
exit 1

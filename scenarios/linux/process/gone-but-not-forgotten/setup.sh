#!/usr/bin/env bash
# Plants the flag for linux/process/gone-but-not-forgotten: writes the resume
# token as the first line of the checkpoint, starts the run (which keeps the
# checkpoint open), then removes the checkpoint the way the cleanup job did.
# The token survives only behind the run's open descriptor.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_ID:?SEV_SCENARIO_ID must be set}"

CHECKPOINT=/var/lib/phoenix-reconcile/run/checkpoint

flag_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$SEV_NONCE" "$SEV_SCENARIO_ID" | sha256sum)
  else
    digest=$(printf '%s:%s' "$SEV_NONCE" "$SEV_SCENARIO_ID" | shasum -a 256)
  fi
  printf 'sev{%s}' "${digest:0:16}"
}
# A ctf environment must never hold the nonce itself: the flag derives from
# it. Identity markers use this one-way token instead.
instance_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:instance' "$SEV_NONCE" | sha256sum)
  else
    digest=$(printf '%s:instance' "$SEV_NONCE" | shasum -a 256)
  fi
  printf '%s' "${digest:0:32}"
}

printf 'resume-token=%s\nrun started %s, 120 batches to replay\n' "$(flag_of)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$CHECKPOINT"

env -u SEV_NONCE -u SEV_SESSION_ID PHOENIX_RECONCILE_INSTANCE="$(instance_of)" setsid nohup /usr/local/lib/phoenix-reconcile/phoenix-reconcile </dev/null >/dev/null 2>&1 &

# Wait until the run holds the checkpoint open, then remove the file.
pid=""
for _ in $(seq 1 20); do
  pid=$(pgrep -f /usr/local/lib/phoenix-reconcile/phoenix-reconcile | head -n1 || true)
  if [ -n "$pid" ] && [ -e "/proc/$pid/fd/7" ]; then
    break
  fi
  sleep 1
done
if [ -z "$pid" ] || [ ! -e "/proc/$pid/fd/7" ]; then
  echo "setup: phoenix-reconcile did not open its checkpoint" >&2
  ps -ef --forest >&2 || true
  exit 1
fi

rm -f "$CHECKPOINT"
sleep 1
if [ -z "$(find "/proc/$pid/fd" -lname '*checkpoint (deleted)' 2>/dev/null)" ]; then
  echo "setup: expected the run to hold the deleted checkpoint open" >&2
  ls -l "/proc/$pid/fd" >&2 || true
  exit 1
fi

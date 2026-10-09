#!/usr/bin/env bash
# Plants the incident for __ID__: starts the service the way the host does,
# breaks it the one way the brief describes, and waits for the SYMPTOM (not
# for the tool or the process) before returning. Keep the whole script,
# including the failure diagnostic, under about 100 s: sev kills it at 120 s.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

STATUS=/var/lib/__SVC__/status/__SVC__.status

# The nonce rides on the original process so check.sh can tell it from a
# restart. Fully detached: new session, no stdio, so the exec that streams
# this script can end while the service lives on under the container's init.
__SVC_ENV__="$SEV_NONCE" setsid nohup /usr/local/lib/__SVC__/__SVC__ </dev/null >/dev/null 2>&1 &

# TODO: break it here (start the injector, edit the config, fill the disk...).

# Wait for the symptom. Bounded: 30 tries of 2 s.
for _ in $(seq 1 30); do
  if [ -f "$STATUS" ] && grep -q '^TODO-symptom' "$STATUS"; then
    exit 0
  fi
  sleep 2
done
echo "setup: the symptom never appeared" >&2
ps -ef --forest >&2 || true
cat "$STATUS" >&2 2>/dev/null || true
exit 1

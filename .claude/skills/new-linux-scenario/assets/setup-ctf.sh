#!/usr/bin/env bash
# Plants the flag for __ID__: starts the service the way the host does and
# hides the flag where the investigation leads (a deleted-but-open file, a
# process environment, a loopback endpoint, a config the service reads...).
# Then waits for the state the trainee will meet, bounded. Keep the whole
# script under about 100 s: sev kills it at 120 s.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_ID:?SEV_SCENARIO_ID must be set}"

# The flag, as spec/scenario-format.md defines it: sev{ + 16 hex of
# sha256("$SEV_NONCE:$SEV_SCENARIO_ID") + }. check.sh computes the same.
flag_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$SEV_NONCE" "$SEV_SCENARIO_ID" | sha256sum)
  else
    digest=$(printf '%s:%s' "$SEV_NONCE" "$SEV_SCENARIO_ID" | shasum -a 256)
  fi
  printf 'sev{%s}' "${digest:0:16}"
}
FLAG=$(flag_of)

# TODO: put the flag where only the investigation finds it. Never leave it
#       in a file the trainee can grep for: `grep -r 'sev{' /` must come
#       up empty once setup is done.

# The nonce rides on the original process so check.sh can tell it from a
# restart. Fully detached: new session, no stdio.
__SVC_ENV__="$SEV_NONCE" setsid nohup /usr/local/lib/__SVC__/__SVC__ </dev/null >/dev/null 2>&1 &

# Wait for the state the trainee will meet. Bounded: 30 tries of 2 s.
for _ in $(seq 1 30); do
  if false; then # TODO: the condition (the fd is open, the port listens...)
    exit 0
  fi
  sleep 2
done
echo "setup: the state never appeared" >&2
ps -ef --forest >&2 || true
exit 1

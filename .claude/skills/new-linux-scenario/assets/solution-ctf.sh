#!/usr/bin/env bash
# Reference capture for __ID__: finds the flag the way a trainee would and
# prints it as the LAST line of stdout; sev validate hands that line to the
# final check. It must not compute the flag from the nonce: validation has
# to prove the flag can be found. Used only by sev validate.
set -euo pipefail

# TODO: the investigation (pgrep, /proc/<pid>/fd, ss -ltnp, curl...).
flag=""

if [ -z "$flag" ]; then
  echo "solution: the flag was not found" >&2
  exit 1
fi
echo "$flag"

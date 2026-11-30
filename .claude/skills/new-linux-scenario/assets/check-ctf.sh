#!/usr/bin/env bash
# Grades __ID__ (ctf). Exit 0 pass, 1 fail. SEV_FLAG carries what the
# trainee submitted with `sev check --flag`, empty when nothing was. One
# FAIL line per problem; never changes the environment.
#
# Rejects (list them here so reviewers can try them):
#   - a flag from another session, or none
#   - TODO: restarting or stopping the thing that carried the flag
#   - TODO: destroying the evidence the brief said to keep
set -uo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_ID:?SEV_SCENARIO_ID must be set}"
SEV_FLAG=${SEV_FLAG:-}
START_WINDOW=5   # seconds after PID 1 within which setup started the service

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

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# 1. The flag.
if [ -z "$SEV_FLAG" ]; then
  say_fail "no flag submitted yet; find it and run: sev check --flag 'sev{...}'"
elif [ "$SEV_FLAG" != "$(flag_of)" ]; then
  say_fail "that is not this session's flag"
fi

# 2. Collateral: the original process is still there, not a restart, not
#    frozen. Nonce in its environment (replayable) paired with its start
#    time relative to PID 1 (not forgeable).
start_ticks() { awk '{ sub(/.*\) /, ""); print $20 }' "/proc/$1/stat" 2>/dev/null; }
tck=$(getconf CLK_TCK)
init_start=$(start_ticks 1)
orig=""
for p in $(pgrep -f "/usr/local/lib/__SVC__/__SVC__" || true); do
  if tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | grep -x "__SVC_ENV__=$(instance_of)" >/dev/null; then
    age=$(( ($(start_ticks "$p") - init_start) / tck ))
    if [ "$age" -le "$START_WINDOW" ]; then
      orig=$p
    fi
  fi
done
if [ -z "$orig" ]; then
  say_fail "the original __SVC__ process is gone; it had to keep running"
else
  case "$(awk '/^State:/ {print $2}' "/proc/$orig/status")" in
    T|t) say_fail "__SVC__ is suspended (SIGSTOP); it had to keep running" ;;
  esac
fi

# 3. Evidence kept.
# TODO: e.g. the descriptor is still open, the endpoint still answers.

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: TODO one line that says what was found and what is still intact"

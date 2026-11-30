#!/usr/bin/env bash
# Grades linux/process/gone-but-not-forgotten (ctf). Exit 0 pass, 1 fail.
# SEV_FLAG carries what the trainee submitted with `sev check --flag`,
# empty when nothing was. Never changes the environment.
#
# Rejects:
#   - a flag from another session, or none
#   - killing, restarting (token replayed or not) or SIGSTOPping the run
#   - a run that no longer holds the deleted checkpoint open (the evidence)
set -uo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_ID:?SEV_SCENARIO_ID must be set}"
SEV_FLAG=${SEV_FLAG:-}
START_WINDOW=5   # seconds after PID 1 within which setup started the run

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
  say_fail "no flag submitted yet; find the resume token and run: sev check --flag 'sev{...}'"
elif [ "$SEV_FLAG" != "$(flag_of)" ]; then
  say_fail "that is not this run's resume token"
fi

# 2. The run is the original one: instance token in its environment (replayable)
#    paired with a start within seconds of PID 1 (not forgeable).
start_ticks() { awk '{ sub(/.*\) /, ""); print $20 }' "/proc/$1/stat" 2>/dev/null; }
tck=$(getconf CLK_TCK)
init_start=$(start_ticks 1)
orig=""
for p in $(pgrep -f /usr/local/lib/phoenix-reconcile/phoenix-reconcile || true); do
  if tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | grep -x "PHOENIX_RECONCILE_INSTANCE=$(instance_of)" >/dev/null; then
    age=$(( ($(start_ticks "$p") - init_start) / tck ))
    if [ "$age" -le "$START_WINDOW" ]; then
      orig=$p
    else
      say_fail "phoenix-reconcile (pid $p) was started ${age}s after the container came up: a restart, not last night's run"
    fi
  fi
done
if [ -z "$orig" ]; then
  say_fail "last night's phoenix-reconcile run is gone; it had to keep running"
else
  case "$(awk '/^State:/ {print $2}' "/proc/$orig/status")" in
    T|t) say_fail "phoenix-reconcile is suspended (SIGSTOP); the run had to keep going" ;;
  esac
  # 3. The evidence: the run still holds its deleted checkpoint open.
  if [ -z "$(find "/proc/$orig/fd" -lname '*checkpoint (deleted)' 2>/dev/null)" ]; then
    say_fail "the run no longer holds its checkpoint open; the descriptor was the only copy of the token"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: resume token recovered from the open descriptor; the run is untouched"

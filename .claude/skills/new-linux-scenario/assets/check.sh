#!/usr/bin/env bash
# Grades __ID__. Exit 0 pass, 1 fail. Prints one FAIL line per problem, in
# words the trainee can act on, and never changes the environment.
#
# Rejects (list them here so reviewers can try them):
#   - TODO: pausing instead of stopping (SIGSTOP)
#   - TODO: restarting the service (even with the nonce replayed from /proc)
#   - TODO: deleting or faking the status file or the log
set -uo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
STATUS=/var/lib/__SVC__/status/__SVC__.status
START_WINDOW=5   # seconds after PID 1 within which setup started the service

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# Identity of the original process: the nonce in its environment, which the
# trainee can read and replay, paired with a fact they cannot forge: it was
# started within START_WINDOW seconds of the container's PID 1.
start_ticks() { awk '{ sub(/.*\) /, ""); print $20 }' "/proc/$1/stat" 2>/dev/null; }
tck=$(getconf CLK_TCK)
init_start=$(start_ticks 1)
orig=""
for p in $(pgrep -f "/usr/local/lib/__SVC__/__SVC__" || true); do
  if tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | grep -x "__SVC_ENV__=$SEV_NONCE" >/dev/null; then
    age=$(( ($(start_ticks "$p") - init_start) / tck ))
    if [ "$age" -le "$START_WINDOW" ]; then
      orig=$p
    else
      say_fail "__SVC__ (pid $p) was started ${age}s after the container came up, so it is a restart, not the original instance"
    fi
  fi
done

# 1. The original service is still there and not frozen.
if [ -z "$orig" ]; then
  say_fail "the original __SVC__ process is gone; it had to keep running"
else
  case "$(awk '/^State:/ {print $2}' "/proc/$orig/status")" in
    T|t) say_fail "__SVC__ is suspended (SIGSTOP); a frozen service is not a fixed one" ;;
  esac
fi

# 2. The injection is gone, not hidden.
# TODO: e.g. no injector process in any state, no toxic, no preloaded library
#       in /proc/<pid>/maps, the config no longer re-arms on restart.

# 3. The symptom is gone: fresh status, judged over a few samples.
ok=0
for _ in $(seq 1 5); do
  if [ -f "$STATUS" ]; then
    line=$(cat "$STATUS")
    ts=${line##*ts=}
    if [ $(( $(date +%s) - ${ts:-0} )) -le 10 ] && printf '%s' "$line" | grep '^ok ' >/dev/null; then
      ok=$((ok + 1))
    fi
  fi
  sleep 1
done
if [ "$ok" -lt 3 ]; then
  say_fail "__SVC__ is still not reporting ok: last status '${line:-none}'"
fi

# 4. Collateral: evidence and configuration kept.
# TODO: e.g. the log still starts with its first line, modes unchanged.

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: TODO one line that says what is right now"

#!/usr/bin/env bash
# Grades linux/network/port-nobody-wrote-down (ctf). Exit 0 pass, 1 fail.
# SEV_FLAG carries what the trainee submitted with `sev check --flag`,
# empty when nothing was. Never changes the environment.
#
# Rejects:
#   - a flag from another session, or none
#   - killing, restarting (token replayed or not) or SIGSTOPping the listener
#   - an endpoint that no longer answers on its port
set -uo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_ID:?SEV_SCENARIO_ID must be set}"
SEV_FLAG=${SEV_FLAG:-}
START_WINDOW=5   # seconds after PID 1 within which setup started the listener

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
  say_fail "no flag submitted yet; pull the receipt and run: sev check --flag 'sev{...}'"
elif [ "$SEV_FLAG" != "$(flag_of)" ]; then
  say_fail "that is not this morning's receipt-id"
fi

# 2. The listener is the original one: instance token in its environment paired
#    with a start within seconds of PID 1. The launcher execs socat, so the
#    listener's command line is socat's.
start_ticks() { awk '{ sub(/.*\) /, ""); print $20 }' "/proc/$1/stat" 2>/dev/null; }
tck=$(getconf CLK_TCK)
init_start=$(start_ticks 1)
orig=""
for p in $(pgrep -f 'socat TCP4-LISTEN:' || true); do
  if tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | grep -x "PHOENIX_ADMIN_INSTANCE=$(instance_of)" >/dev/null; then
    age=$(( ($(start_ticks "$p") - init_start) / tck ))
    if [ "$age" -le "$START_WINDOW" ]; then
      orig=$p
    else
      say_fail "phoenix-admin (pid $p) was started ${age}s after the container came up: a restart, not the morning's listener"
    fi
  fi
done
if [ -z "$orig" ]; then
  say_fail "the phoenix-admin listener is gone; it had to stay up for the noon pull"
else
  case "$(awk '/^State:/ {print $2}' "/proc/$orig/status")" in
    T|t) say_fail "phoenix-admin is suspended (SIGSTOP); a frozen endpoint will not answer at noon" ;;
  esac
  # 3. It still answers on its port.
  port=$(tr '\0' '\n' < "/proc/$orig/cmdline" | sed -n 's/^TCP4-LISTEN:\([0-9]*\),.*/\1/p')
  if [ -z "$port" ]; then
    say_fail "cannot tell which port phoenix-admin listens on from its command line"
  elif [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:$port/healthz" || true)" != "200" ]; then
    say_fail "phoenix-admin no longer answers on 127.0.0.1:$port"
  fi
fi

# 4. The key file is as it was.
mode=$(stat -c %a /etc/phoenix-admin/admin.conf 2>/dev/null)
if [ "$mode" != "640" ]; then
  say_fail "/etc/phoenix-admin/admin.conf has mode ${mode:-missing}; it was to stay as it is"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: receipt pulled through the endpoint, which is still listening for the noon pull"

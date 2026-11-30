#!/usr/bin/env bash
# Grades linux/tls/served-not-stored (ctf). Exit 0 pass, 1 fail. SEV_FLAG
# carries what the trainee submitted with `sev check --flag`, empty when
# nothing was. Never changes the environment.
#
# Rejects:
#   - a flag from another session, or none
#   - the gateway restarted (with or without the token replayed), stopped or
#     replaced: the served certificate is the evidence, and only the original
#     process has it
set -uo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_ID:?SEV_SCENARIO_ID must be set}"
SEV_FLAG=${SEV_FLAG:-}
START_WINDOW=10   # seconds after PID 1 within which setup started the gateway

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
  say_fail "no flag submitted yet; find the game-day ticket and run: sev check --flag 'sev{...}'"
elif [ "$SEV_FLAG" != "$(flag_of)" ]; then
  say_fail "that is not last night's ticket"
fi

# 2. The gateway is the original process: instance token in its environment paired
#    with a start within seconds of PID 1. Its environment carries the
#    fingerprint of the certificate it loaded.
start_ticks() { awk '{ sub(/.*\) /, ""); print $20 }' "/proc/$1/stat" 2>/dev/null; }
tck=$(getconf CLK_TCK)
init_start=$(start_ticks 1)
orig=""
for p in $(pgrep -f 'socat openssl-listen:8443,' || true); do
  if tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | grep -x "PHOENIX_GATEWAY_INSTANCE=$(instance_of)" >/dev/null; then
    age=$(( ($(start_ticks "$p") - init_start) / tck ))
    if [ "$age" -le "$START_WINDOW" ]; then
      orig=$p
    else
      say_fail "phoenix-gateway (pid $p) was started ${age}s after the container came up: a restart, and a restart loaded this morning's certificate"
    fi
  fi
done
if [ -z "$orig" ]; then
  say_fail "last night's phoenix-gateway process is gone; it had to keep running"
else
  case "$(awk '/^State:/ {print $2}' "/proc/$orig/status")" in
    T|t) say_fail "phoenix-gateway is suspended (SIGSTOP); it had to keep running" ;;
  esac
  # 3. It still presents last night's certificate.
  loaded=$(tr '\0' '\n' < "/proc/$orig/environ" | sed -n 's/^PHOENIX_GATEWAY_CERT_SHA256=//p')
  served=$(echo | timeout 10 openssl s_client -connect 127.0.0.1:8443 -servername phoenix-gateway.internal 2>/dev/null \
    | openssl x509 -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//')
  if [ "$served" != "$loaded" ]; then
    say_fail "the gateway no longer presents last night's certificate (served ${served:-nothing})"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the ticket was read from the certificate the gateway presents; the gateway is untouched"

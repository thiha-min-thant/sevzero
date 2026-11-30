#!/usr/bin/env bash
# Grades linux/tls/rotated-root. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the environment.
#
# Rejects:
#   - the old root dropped from the bundle (the archive still chains to it)
#   - the bundle filled with anything but the two roots (leaves, issuing CAs)
#   - a world-writable bundle
#   - any of the three processes stopped, restarted or replaced
set -uo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
BUNDLE=/etc/phoenix-reporter/ca-bundle.pem
STATUS=/var/lib/phoenix-reporter/status/phoenix-reporter.status
START_WINDOW=10   # seconds after PID 1 within which setup started the services

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
fp() { openssl x509 -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//'; }

# 1. The three original processes: nonce in the environment paired with a
#    start within seconds of PID 1.
start_ticks() { awk '{ sub(/.*\) /, ""); print $20 }' "/proc/$1/stat" 2>/dev/null; }
tck=$(getconf CLK_TCK)
init_start=$(start_ticks 1)
original() { # original <label> <pgrep pattern> <env var>; sets ORIG to the pid, or empty
  local label=$1 pat=$2 var=$3 p age
  ORIG=""
  for p in $(pgrep -f "$pat" || true); do
    if tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | grep -x "$var=$SEV_NONCE" >/dev/null; then
      age=$(( ($(start_ticks "$p") - init_start) / tck ))
      if [ "$age" -le "$START_WINDOW" ]; then
        ORIG=$p
      else
        say_fail "$label (pid $p) was started ${age}s after the container came up: a restart; nothing was to be restarted"
      fi
    fi
  done
  if [ -z "$ORIG" ]; then
    say_fail "the original $label process is gone; nothing was to be restarted"
    return
  fi
  case "$(awk '/^State:/ {print $2}' "/proc/$ORIG/status")" in
    T|t) say_fail "$label is suspended (SIGSTOP)" ;;
  esac
}
original phoenix-reporter /usr/local/lib/phoenix-reporter/phoenix-reporter PHOENIX_REPORTER_INSTANCE
rep=$ORIG
original phoenix-gateway 'socat openssl-listen:8443,' PHOENIX_GATEWAY_INSTANCE
original phoenix-archive 'socat openssl-listen:8444,' PHOENIX_ARCHIVE_INSTANCE
if [ -z "$rep" ]; then
  exit 1
fi
old_fp=$(tr '\0' '\n' < "/proc/$rep/environ" | sed -n 's/^LEDGER_PKI_OLD_ROOT_SHA256=//p')
new_fp=$(tr '\0' '\n' < "/proc/$rep/environ" | sed -n 's/^LEDGER_PKI_NEW_ROOT_SHA256=//p')

# 2. The bundle: both roots, nothing else, not writable by the world.
have_old=0; have_new=0; others=0
while IFS= read -r f; do
  case "$f" in
    "$old_fp") have_old=1 ;;
    "$new_fp") have_new=1 ;;
    *) others=$((others + 1)) ;;
  esac
done < <(awk '/BEGIN CERT/{n++} {print > "/tmp/.bundle." n}' "$BUNDLE" 2>/dev/null; for c in /tmp/.bundle.*; do [ -f "$c" ] && fp < "$c"; rm -f "$c"; done)
if [ "$have_new" -ne 1 ]; then
  say_fail "the reporter's bundle does not trust the new Ledger root; the gateway chains to it"
fi
if [ "$have_old" -ne 1 ]; then
  say_fail "the old Ledger root was dropped from the bundle; the archive chains to it until Friday"
fi
if [ "$others" -ne 0 ]; then
  say_fail "the bundle holds $others certificate(s) that are not a Ledger root; a trust store carries roots, not leaves or issuing CAs"
fi
mode=$(stat -c %a "$BUNDLE" 2>/dev/null)
case "$mode" in
  644|640|600|444|440|400) ;;
  *) say_fail "$BUNDLE has mode ${mode:-missing}; a trust store the world can write is no trust store" ;;
esac

# 3. Both servers verify against the bundle as it is.
for pair in phoenix-gateway:8443 phoenix-archive:8444; do
  name=${pair%%:*}; port=${pair##*:}
  if ! echo | timeout 10 openssl s_client -connect "127.0.0.1:$port" -servername "$name.internal" -CAfile "$BUNDLE" -verify_return_error >/dev/null 2>&1; then
    say_fail "$name does not verify against the reporter's bundle"
  fi
done

# 4. The symptom is gone: both pulls ok, fresh, over a few samples.
ok=0
for _ in $(seq 1 5); do
  if [ -f "$STATUS" ]; then
    line=$(cat "$STATUS")
    ts=${line##*ts=}
    if [ $(( $(date +%s) - ${ts:-0} )) -le 10 ] && printf '%s' "$line" | grep '^phoenix-gateway=ok phoenix-archive=ok ' >/dev/null; then
      ok=$((ok + 1))
    fi
  fi
  sleep 1
done
if [ "$ok" -lt 3 ]; then
  say_fail "the reporter still fails a pull: last status '${line:-none}'"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the reporter trusts both roots and verifies the gateway and the archive"

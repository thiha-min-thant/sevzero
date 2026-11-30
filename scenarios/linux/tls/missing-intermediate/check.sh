#!/usr/bin/env bash
# Grades linux/tls/missing-intermediate. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the environment.
#
# Rejects:
#   - the issuing CA (or the leaf, or anything) added to the reporter's bundle
#   - a different certificate served (self-made PKI, re-minted leaf)
#   - a gateway started by hand with other paths or options
#   - the reporter stopped, restarted or replaced by a copy
set -uo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
TLS=/etc/phoenix-gateway/tls
BUNDLE=/etc/phoenix-reporter/ca-bundle.pem
STATUS=/var/lib/phoenix-reporter/status/phoenix-reporter.status
START_WINDOW=10   # seconds after PID 1 within which setup started the reporter

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
fp() { openssl x509 -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//'; }

# 1. The reporter is the original process: nonce in its environment paired
#    with a start within seconds of PID 1. Its environment then tells us
#    which PKI the session was minted with.
start_ticks() { awk '{ sub(/.*\) /, ""); print $20 }' "/proc/$1/stat" 2>/dev/null; }
tck=$(getconf CLK_TCK)
init_start=$(start_ticks 1)
rep=""
for p in $(pgrep -f /usr/local/lib/phoenix-reporter/phoenix-reporter || true); do
  if tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | grep -x "PHOENIX_REPORTER_INSTANCE=$SEV_NONCE" >/dev/null; then
    age=$(( ($(start_ticks "$p") - init_start) / tck ))
    if [ "$age" -le "$START_WINDOW" ]; then
      rep=$p
    else
      say_fail "phoenix-reporter (pid $p) was started ${age}s after the container came up: a restart, not the original"
    fi
  fi
done
if [ -z "$rep" ]; then
  say_fail "the original phoenix-reporter process is gone; it had to keep running"
  exit 1
fi
case "$(awk '/^State:/ {print $2}' "/proc/$rep/status")" in
  T|t) say_fail "phoenix-reporter is suspended (SIGSTOP); a frozen reporter reports nothing" ;;
esac
root_fp=$(tr '\0' '\n' < "/proc/$rep/environ" | sed -n 's/^LEDGER_PKI_ROOT_SHA256=//p')
leaf_fp=$(tr '\0' '\n' < "/proc/$rep/environ" | sed -n 's/^LEDGER_PKI_LEAF_SHA256=//p')

# 2. The trust bundle is what policy says: the root alone.
n=$(grep -c 'BEGIN CERTIFICATE' "$BUNDLE" 2>/dev/null || echo 0)
if [ "$n" != "1" ] || [ "$(fp < "$BUNDLE")" != "$root_fp" ]; then
  say_fail "$BUNDLE no longer holds the Ledger root CA alone ($n certificate(s)); the reporter pins the root, fix the gateway"
fi

# 3. The gateway runs from its launcher, with the launcher's paths.
gw=$(pgrep -f "socat openssl-listen:8443,bind=127.0.0.1,reuseaddr,fork,cert=$TLS/server.pem,key=$TLS/server.key,verify=0 SYSTEM:/usr/local/lib/phoenix-gateway/handle" | head -n1 || true)
if [ -z "$gw" ]; then
  if pgrep -f 'socat openssl-listen:8443' >/dev/null; then
    say_fail "something listens on 8443 but not phoenix-gateway as its launcher starts it; serve from $TLS through /usr/local/lib/phoenix-gateway/phoenix-gateway"
  else
    say_fail "phoenix-gateway is not running"
  fi
fi

# 4. What the gateway sends: the PKI team's leaf, followed by its issuer,
#    and the whole thing verifies against the root alone.
served=$(echo | timeout 10 openssl s_client -connect 127.0.0.1:8443 -servername phoenix-gateway.internal -showcerts 2>/dev/null | awk '/BEGIN CERT/,/END CERT/')
count=$(printf '%s\n' "$served" | grep -c 'BEGIN CERTIFICATE')
if [ "$count" -lt 2 ]; then
  say_fail "the gateway sends $count certificate(s); a client that trusts only the root needs the issuing CA's certificate too"
else
  leaf=$(printf '%s\n' "$served" | awk '/BEGIN CERT/{n++} n==1')
  if [ "$(printf '%s\n' "$leaf" | fp)" != "$leaf_fp" ]; then
    say_fail "the gateway serves a different certificate than the one the PKI team issued; use theirs"
  fi
  rest=$(printf '%s\n' "$served" | awk '/BEGIN CERT/{n++} n>=2')
  if ! printf '%s\n' "$leaf" | openssl verify -CAfile "$BUNDLE" -untrusted <(printf '%s\n' "$rest") >/dev/null 2>&1; then
    say_fail "the chain the gateway sends does not verify against the root alone"
  fi
fi

# 5. The symptom is gone: fresh ok status over a few samples.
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
  say_fail "phoenix-reporter still cannot verify the gateway: last status '${line:-none}'"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the gateway sends its chain, the reporter verifies it against the root alone"

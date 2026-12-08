#!/usr/bin/env bash
# Grades linux/process/guided-first-triage step by step.
# Emits STEP <N>: PASS or STEP <N>: FAIL for each of the 3 guided steps.
set -uo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

HEARTBEAT=/var/lib/ledger/heartbeat.log
HASH_FILE=/var/lib/ledger/.runaway.sha
PID_FILE=/home/sev/runaway.pid
STATUS_FILE=/home/sev/triage.status

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# Step 1: trainee identified the runaway worker PID and saved it to /home/sev/runaway.pid.
step1_ok=0
if [ ! -f "$PID_FILE" ]; then
  echo "STEP 1: FAIL - $PID_FILE does not exist yet"
  say_fail "write the PID of wren-burn to $PID_FILE"
elif [ ! -f "$HASH_FILE" ]; then
  echo "STEP 1: FAIL - session state missing ($HASH_FILE)"
  say_fail "session metadata $HASH_FILE was removed"
else
  got_pid=$(tr -d '[:space:]' < "$PID_FILE")
  want_hash=$(tr -d '[:space:]' < "$HASH_FILE")
  if ! printf '%s\n' "$got_pid" | grep -E '^[0-9]+$' >/dev/null; then
    echo "STEP 1: FAIL - $PID_FILE must contain a single numeric PID"
    say_fail "$PID_FILE does not contain a valid PID (got '${got_pid:-empty}')"
  else
    got_hash=$(printf '%s:%s' "$SEV_NONCE" "$got_pid" | sha256sum | awk '{print $1}')
    if [ "$got_hash" = "$want_hash" ]; then
      echo "STEP 1: PASS - runaway worker PID recorded"
      step1_ok=1
    else
      echo "STEP 1: FAIL - PID in $PID_FILE does not match wren-burn"
      say_fail "$PID_FILE has PID $got_pid, which is not the runaway wren-burn worker"
    fi
  fi
fi

# Step 2: runaway wren-burn process is stopped (not running or suspended).
step2_ok=0
if pgrep -f /usr/local/lib/wren/wren-burn >/dev/null; then
  echo "STEP 2: FAIL - wren-burn is still running"
  say_fail "wren-burn is still running (or suspended); terminate it"
else
  echo "STEP 2: PASS - wren-burn is stopped"
  step2_ok=1
fi

# Step 3: phoenix-worker is still running, heartbeat.log is intact and ticking,
# and /home/sev/triage.status reads "healthy" after wren-burn is stopped.
step3_fail=0
if ! pgrep -f /usr/local/lib/ledger/phoenix-worker >/dev/null; then
  say_fail "phoenix-worker is not running; keep the healthy service alive"
  step3_fail=1
fi
if [ ! -f "$HEARTBEAT" ]; then
  say_fail "$HEARTBEAT is missing; do not remove the service heartbeat log"
  step3_fail=1
elif ! head -n 1 "$HEARTBEAT" | grep "ledger-session $SEV_NONCE" >/dev/null; then
  say_fail "$HEARTBEAT lost its session header; do not truncate or replace it"
  step3_fail=1
else
  lines1=$(wc -l < "$HEARTBEAT")
  sleep 2
  lines2=$(wc -l < "$HEARTBEAT")
  if [ "$lines2" -le "$lines1" ]; then
    say_fail "$HEARTBEAT is not receiving new heartbeats ($lines1 -> $lines2 lines in 2s)"
    step3_fail=1
  fi
fi
if [ ! -f "$STATUS_FILE" ]; then
  say_fail "$STATUS_FILE does not exist yet; write 'healthy' to it once verified"
  step3_fail=1
else
  status_val=$(tr -d '[:space:]' < "$STATUS_FILE")
  if [ "$status_val" != "healthy" ]; then
    say_fail "$STATUS_FILE contains '${status_val:-empty}', expected 'healthy'"
    step3_fail=1
  fi
fi
if [ "$step2_ok" -ne 1 ]; then
  step3_fail=1
fi

if [ "$step3_fail" -eq 0 ]; then
  echo "STEP 3: PASS - phoenix-worker is healthy and verified"
else
  echo "STEP 3: FAIL - healthy service verification incomplete"
fi

if [ "$fail" -ne 0 ] || [ "$step1_ok" -ne 1 ] || [ "$step2_ok" -ne 1 ] || [ "$step3_fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: runaway worker identified and stopped; phoenix-worker is healthy"

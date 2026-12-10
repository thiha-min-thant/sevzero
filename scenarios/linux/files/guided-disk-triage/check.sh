#!/usr/bin/env bash
# Grades linux/files/guided-disk-triage step by step.
# Emits STEP <N>: PASS or STEP <N>: FAIL for each of the 4 guided steps.
set -uo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

STATUS_LOG=/var/lib/ledger/status.log
JOURNAL=/var/lib/ledger/journal/entries.db
RUNAWAY=/var/lib/ledger/spool/wren-export.tmp
CONSUMER_FILE=/home/sev/consumer.path
KEEP_FILE=/home/sev/keep.path
TRIAGE_FILE=/home/sev/triage.status
LIMIT_MB=32
LIMIT_TOTAL_KB=5120

session_tag=$(printf '%s:session' "$SEV_NONCE" | sha256sum | awk '{print $1}')
journal_tag=$(printf '%s:journal' "$SEV_NONCE" | sha256sum | awk '{print $1}')
spool_tag=$(printf '%s:spool' "$SEV_NONCE" | sha256sum | awk '{print $1}')
inst_tag=$(printf '%s:instance' "$SEV_NONCE" | sha256sum | awk '{print $1}')

header_len=$(printf '# ledger-journal %s\n' "$journal_tag" | wc -c | tr -d '[:space:]')
expected_journal_size=$((header_len + 2097152))

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

is_world_writable() {
  local mode
  mode=$(stat -c '%a' "$1" 2>/dev/null || echo "")
  case "$mode" in
    *[2367]) return 0 ;;
    *) return 1 ;;
  esac
}

start_ticks() {
  awk '{ sub(/.*\) /, ""); print $20 }' "/proc/$1/stat" 2>/dev/null || echo ""
}

# Verify required ledger journal integrity (reused by Steps 2, 3, and 4).
journal_ok=1
if [ ! -f "$JOURNAL" ] || [ -L "$JOURNAL" ]; then
  say_fail "$JOURNAL is missing or a symlink; do not remove or replace required ledger state"
  journal_ok=0
elif is_world_writable "$JOURNAL"; then
  say_fail "$JOURNAL is world-writable; keep its original permissions"
  journal_ok=0
else
  got_header=$(head -n 1 "$JOURNAL" 2>/dev/null || true)
  got_size=$(stat -c '%s' "$JOURNAL" 2>/dev/null || echo 0)
  if [ "$got_header" != "# ledger-journal $journal_tag" ] || [ "$got_size" -ne "$expected_journal_size" ]; then
    say_fail "$JOURNAL was modified or truncated (size ${got_size}, expected ${expected_journal_size}); keep required ledger state intact"
    journal_ok=0
  fi
fi

# Step 1: trainee identified the runaway spool file and recorded its path.
step1_ok=0
if [ ! -f "$CONSUMER_FILE" ]; then
  echo "STEP 1: FAIL - $CONSUMER_FILE does not exist yet"
  say_fail "write the full path of the runaway spool file to $CONSUMER_FILE"
else
  got_consumer=$(tr -d '[:space:]' < "$CONSUMER_FILE")
  if [ "$got_consumer" = "$RUNAWAY" ]; then
    echo "STEP 1: PASS - runaway spool consumer identified"
    step1_ok=1
  else
    echo "STEP 1: FAIL - $CONSUMER_FILE does not name the runaway spool file"
    say_fail "$CONSUMER_FILE contains '${got_consumer:-empty}', expected $RUNAWAY"
  fi
fi

# Step 2: trainee identified the required ledger journal file and kept it intact.
step2_ok=0
if [ ! -f "$KEEP_FILE" ]; then
  echo "STEP 2: FAIL - $KEEP_FILE does not exist yet"
  say_fail "write the full path of the required ledger journal to $KEEP_FILE"
elif [ "$journal_ok" -ne 1 ]; then
  echo "STEP 2: FAIL - required ledger journal is missing or altered"
else
  got_keep=$(tr -d '[:space:]' < "$KEEP_FILE")
  if [ "$got_keep" = "$JOURNAL" ]; then
    echo "STEP 2: PASS - required ledger journal verified"
    step2_ok=1
  else
    echo "STEP 2: FAIL - $KEEP_FILE does not name the required ledger journal"
    say_fail "$KEEP_FILE contains '${got_keep:-empty}', expected $JOURNAL"
  fi
fi

# Step 3: runaway spool file deleted, usage under 32M, not moved aside, journal intact.
step3_fail=0
if [ -e "$RUNAWAY" ] || [ -L "$RUNAWAY" ]; then
  say_fail "$RUNAWAY still exists; delete the runaway temporary spool file"
  step3_fail=1
fi
used_mb=$(du -sm /var/lib/ledger 2>/dev/null | awk '{print $1}')
used_mb=${used_mb:-999}
if [ "$used_mb" -gt "$LIMIT_MB" ]; then
  say_fail "/var/lib/ledger still uses ${used_mb}M (limit is ${LIMIT_MB}M)"
  step3_fail=1
fi
scan_dirs=()
for d in /var/lib/ledger /home/sev /tmp /var/tmp /dev/shm /run/lock /var/lock; do
  if [ -d "$d" ] && [ ! -L "$d" ]; then
    scan_dirs+=("$d")
  fi
done
hidden_dirs=$(find "${scan_dirs[@]}" -type d \( ! -readable -o ! -executable \) 2>/dev/null || true)
if [ -n "$hidden_dirs" ]; then
  say_fail "unreadable directory found under writable paths ($hidden_dirs); delete wren-export.tmp instead of hiding it"
  step3_fail=1
fi
stray=$(find "${scan_dirs[@]}" -type f -name 'wren-export.tmp' ! -path "$RUNAWAY" 2>/dev/null || true)
if [ -n "$stray" ]; then
  say_fail "wren-export.tmp was moved instead of deleted ($stray)"
  step3_fail=1
fi
big_files=$(find "${scan_dirs[@]}" -type f ! -path "$RUNAWAY" ! -path "$JOURNAL" -size +10M 2>/dev/null || true)
if [ -n "$big_files" ]; then
  say_fail "large file found outside ledger journal ($big_files); delete wren-export.tmp instead of moving or renaming it"
  step3_fail=1
fi
moved_spool=""
while IFS= read -r candidate; do
  [ -n "$candidate" ] || continue
  first_line=$(head -c 80 "$candidate" 2>/dev/null | tr -d '\0' || true)
  if [ "$first_line" = "# ledger-spool $spool_tag" ]; then
    moved_spool="${moved_spool:+${moved_spool}, }$candidate"
  fi
done < <(find "${scan_dirs[@]}" -type f ! -path "$RUNAWAY" ! -path "$JOURNAL" ! -path "$STATUS_LOG" 2>/dev/null || true)
if [ -n "$moved_spool" ]; then
  say_fail "runaway spool file was moved or renamed instead of deleted ($moved_spool)"
  step3_fail=1
fi
total_kb=$(du -sk "${scan_dirs[@]}" 2>/dev/null | awk '{sum += $1} END {print sum + 0}' || true)
total_kb=${total_kb:-999999}
if [ "$total_kb" -gt "$LIMIT_TOTAL_KB" ]; then
  say_fail "total disk usage across writable directories is ${total_kb} KiB (limit is ${LIMIT_TOTAL_KB} KiB); delete wren-export.tmp instead of moving or splitting it"
  step3_fail=1
fi
if [ "$journal_ok" -ne 1 ]; then
  step3_fail=1
fi

if [ "$step3_fail" -eq 0 ]; then
  echo "STEP 3: PASS - runaway spool file removed and journal intact"
else
  echo "STEP 3: FAIL - cleanup incomplete or required state damaged"
fi

# Step 4: original phoenix-ledgerd is running (not paused/restarted), status.log is
# intact and appending healthy lines, and /home/sev/triage.status reads "recovered".
step4_fail=0
pids=$(pgrep -f '^([^ ]*/)?(bash|sh|dash) /usr/local/lib/ledger/phoenix-ledgerd$' || true)
pid_count=$(printf '%s\n' "$pids" | awk 'NF {n++} END {print n+0}')
if [ "$pid_count" -ne 1 ]; then
  say_fail "expected 1 phoenix-ledgerd process, found $pid_count; keep the original service running"
  step4_fail=1
else
  pid=$(printf '%s\n' "$pids" | awk 'NF {print $1; exit}')
  state=$(awk '/^State:/ {print $2}' "/proc/$pid/status" 2>/dev/null || echo "")
  case "$state" in
    T|t)
      say_fail "phoenix-ledgerd (pid $pid) is suspended (SIGSTOP); a frozen service is not a recovered one"
      step4_fail=1
      ;;
    Z|"")
      say_fail "phoenix-ledgerd (pid $pid) is not running cleanly (state '${state:-unknown}')"
      step4_fail=1
      ;;
  esac

  if ! tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | grep "^LEDGER_INSTANCE=${inst_tag}$" >/dev/null; then
    say_fail "phoenix-ledgerd (pid $pid) is missing its session instance marker; do not restart it"
    step4_fail=1
  fi

  tck=$(getconf CLK_TCK 2>/dev/null || echo 100)
  init_start=$(start_ticks 1)
  proc_start=$(start_ticks "$pid")
  if [ -n "$init_start" ] && [ -n "$proc_start" ]; then
    age=$(( (proc_start - init_start) / tck ))
    if [ "$age" -gt 15 ]; then
      say_fail "phoenix-ledgerd (pid $pid) started ${age}s after container init, so it is a restart"
      step4_fail=1
    fi
  fi
fi

if [ ! -f "$STATUS_LOG" ] || [ -L "$STATUS_LOG" ]; then
  say_fail "$STATUS_LOG is missing or a symlink; do not remove the service status log"
  step4_fail=1
elif is_world_writable "$STATUS_LOG"; then
  say_fail "$STATUS_LOG is world-writable; keep its original permissions"
  step4_fail=1
elif [ "$(head -n 1 "$STATUS_LOG" 2>/dev/null || true)" != "# ledger-session $session_tag" ]; then
  say_fail "$STATUS_LOG lost its session header; do not truncate or replace it"
  step4_fail=1
else
  lines1=$(wc -l < "$STATUS_LOG" | tr -d '[:space:]')
  sleep 2
  lines2=$(wc -l < "$STATUS_LOG" | tr -d '[:space:]')
  if [ "$lines2" -le "$lines1" ]; then
    say_fail "$STATUS_LOG is not receiving new entries ($lines1 -> $lines2 lines in 2s)"
    step4_fail=1
  elif ! tail -n +$((lines1 + 1)) "$STATUS_LOG" | grep 'INFO phoenix-ledgerd healthy:' >/dev/null; then
    say_fail "$STATUS_LOG is not logging 'INFO phoenix-ledgerd healthy:' yet"
    step4_fail=1
  fi
fi

if [ ! -f "$TRIAGE_FILE" ]; then
  say_fail "$TRIAGE_FILE does not exist yet; write 'recovered' to it once verified"
  step4_fail=1
else
  status_val=$(tr -d '[:space:]' < "$TRIAGE_FILE")
  if [ "$status_val" != "recovered" ]; then
    say_fail "$TRIAGE_FILE contains '${status_val:-empty}', expected 'recovered'"
    step4_fail=1
  fi
fi

if [ "$step3_fail" -ne 0 ]; then
  step4_fail=1
fi

if [ "$step4_fail" -eq 0 ]; then
  echo "STEP 4: PASS - phoenix-ledgerd recovered and verified"
else
  echo "STEP 4: FAIL - service recovery verification incomplete"
fi

if [ "$fail" -ne 0 ] || [ "$step1_ok" -ne 1 ] || [ "$step2_ok" -ne 1 ] || [ "$step3_fail" -ne 0 ] || [ "$step4_fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: runaway spool consumer removed; ledger journal intact and phoenix-ledgerd healthy"

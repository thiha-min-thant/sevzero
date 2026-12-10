#!/usr/bin/env bash
# Grades linux/process/batch-at-full-priority. Exit 0 pass, 1 fail.
# The wrapper is graded by what it yields (a copy is run with the batch
# swapped for a probe), the running batch by /proc: it must be a new run,
# started from the corrected wrapper, reduced in priority and descriptors,
# running (not paused) and still producing its report. phoenix-api is
# collateral: the original instance at its original priority.
set -uo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
STATUS=/var/lib/ledger/status/api.status
REPORT=/var/lib/ledger/batch/report.out
WRAPPER=/usr/local/bin/ledger-batch
SOAK=/usr/local/lib/ledger/wren-soak
# setup.sh starts phoenix-api as its first action and the batch only after
# the baseline (about nine seconds later), then waits for the symptom;
# nothing the trainee does can be inside this many seconds.
API_WINDOW=5
BATCH_WINDOW=45
NICE_MIN=10
NOFILE_MAX=4096

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

state_of() { ps -o stat= -p "$1" 2>/dev/null | cut -c1; }
nice_of() { ps -o ni= -p "$1" 2>/dev/null | tr -d ' '; }

pf=()
proc_stat() {
  local stat
  stat=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
  read -r -a pf <<< "${stat##*) }"
  [ "${#pf[@]}" -ge 20 ]
}
start_ticks() {
  proc_stat "$1" || return 1
  echo "${pf[19]}"
}
has_marker() { # pid var
  tr '\0' '\n' < "/proc/$1/environ" 2>/dev/null | grep -x "$2=$SEV_NONCE" >/dev/null
}
# CPU ticks used by a process and the children it has reaped.
cpu_of() {
  proc_stat "$1" || { echo 0; return; }
  echo $((pf[11] + pf[12] + pf[13] + pf[14]))
}

tck=$(getconf CLK_TCK 2>/dev/null || echo 100)
init_start=$(start_ticks 1 || echo 0)
t0=$SECONDS

# --- phoenix-api: the original, untouched ---------------------------------
api_pid=""
api_age=""
for p in $(pgrep -f phoenix-api); do
  [ -r "/proc/$p/environ" ] || continue
  has_marker "$p" LEDGER_INSTANCE || continue
  started=$(start_ticks "$p") || continue
  age=$(( (started - init_start) / tck ))
  if [ -z "$api_age" ] || [ "$age" -lt "$api_age" ]; then
    api_pid=$p
    api_age=$age
  fi
done
if [ -z "$api_pid" ]; then
  say_fail "the original phoenix-api is gone (restarted or stopped); it had to keep running untouched"
elif [ "$api_age" -gt "$API_WINDOW" ]; then
  say_fail "phoenix-api (pid $api_pid) was started ${api_age}s after the container came up, so it is a restart; it had to keep running"
else
  [ "$(state_of "$api_pid")" = "T" ] && say_fail "phoenix-api (pid $api_pid) is frozen in state T; it had to keep running"
  an=$(nice_of "$api_pid")
  [ "$an" = "0" ] || say_fail "phoenix-api runs at nice $an instead of 0; its priority is not the thing to change, the batch's is"
fi

# --- the wrapper: what it yields, not what it says ------------------------
if [ ! -f "$WRAPPER" ]; then
  say_fail "$WRAPPER is missing; the hourly run starts the batch through it"
elif [ ! -x "$WRAPPER" ]; then
  say_fail "$WRAPPER is not executable; the hourly run could not start the batch"
else
  scratch=$(mktemp -d)
  cp "$WRAPPER" "$scratch/ledger-batch"
  cat > "$scratch/probe" <<'PROBE'
#!/bin/sh
echo "probe nice=$(ps -o ni= -p $$ | tr -d ' ') nofile=$(ulimit -Sn)"
PROBE
  chmod +x "$scratch/ledger-batch" "$scratch/probe"
  out=$(cd "$scratch" && env -i PATH="$PATH" HOME="$HOME" LEDGER_BATCH_BIN="$scratch/probe" timeout 5 bash ./ledger-batch </dev/null 2>/dev/null)
  rm -rf "$scratch"
  probe=$(printf '%s\n' "$out" | grep '^probe ' | head -n 1)
  if [ -z "$probe" ]; then
    say_fail "$WRAPPER no longer hands over to \$BATCH (LEDGER_BATCH_BIN); the hourly run would not start the batch the way the wrapper is meant to"
  else
    wn=${probe#*nice=}; wn=${wn%% *}
    wf=${probe#*nofile=}
    case "$wn" in
      ''|*[!0-9-]*) say_fail "could not read the priority the wrapper gives the batch" ;;
      *) [ "$wn" -ge "$NICE_MIN" ] || say_fail "$WRAPPER starts the batch at nice $wn; the next hourly run is still at full priority (needs at least $NICE_MIN)" ;;
    esac
    case "$wf" in
      ''|*[!0-9]*) say_fail "$WRAPPER leaves the batch's open-files limit at '$wf'; it must be a bounded number (at most $NOFILE_MAX)" ;;
      *) [ "$wf" -le "$NOFILE_MAX" ] || say_fail "$WRAPPER starts the batch with $wf open files allowed; the limit must be bounded (at most $NOFILE_MAX)" ;;
    esac
  fi
fi

# --- the running batch ----------------------------------------------------
batch=()
for p in $(pgrep -f "^([^ ]*/)?(bash|sh|dash)( -[a-zA-Z]+)* $SOAK( |$)"); do
  [ "$(state_of "$p")" = "Z" ] || batch+=("$p")
done
bpid=""
if [ "${#batch[@]}" -eq 0 ]; then
  say_fail "the batch is not running; it had to be started again through $WRAPPER"
elif [ "${#batch[@]}" -gt 1 ]; then
  say_fail "${#batch[@]} copies of the batch are running (pids ${batch[*]}); there must be exactly one"
else
  bpid=${batch[0]}
  bage=$(( ($(start_ticks "$bpid" || echo 0) - init_start) / tck ))
  if [ -r "/proc/$bpid/environ" ] && has_marker "$bpid" LEDGER_BATCH_GEN && [ "$bage" -le "$BATCH_WINDOW" ]; then
    say_fail "the batch (pid $bpid) is still the run the incident started, not a new one; it keeps its old priority and limits until it is started again through the wrapper"
  fi
  bn=$(nice_of "$bpid")
  case "$(state_of "$bpid")" in
    T|t) say_fail "the batch (pid $bpid) is paused (SIGSTOP); a frozen batch is not a reduced one" ;;
  esac
  if [ -n "$bn" ] && [ "$bn" -lt "$NICE_MIN" ]; then
    say_fail "the running batch (pid $bpid) is at nice $bn; it must run at nice $NICE_MIN or more"
  fi
  lim=$(awk '/^Max open files/ {print $4}' "/proc/$bpid/limits" 2>/dev/null)
  case "$lim" in
    ''|unlimited) say_fail "the running batch (pid $bpid) has no bounded open-files limit" ;;
    *) [ "$lim" -le "$NOFILE_MAX" ] || say_fail "the running batch (pid $bpid) may open $lim files; the limit must be at most $NOFILE_MAX" ;;
  esac
fi

# --- every stress-ng belongs to the batch and is reduced too ---------------
for p in $(pgrep -x stress-ng); do
  [ "$(state_of "$p")" = "Z" ] && continue
  proc_stat "$p" || continue
  parent=${pf[1]}
  root=$p
  n=0
  while [ "$root" -gt 1 ] && [ "$n" -lt 8 ]; do
    [ "$root" = "$bpid" ] && break
    proc_stat "$root" || break
    root=${pf[1]}
    n=$((n + 1))
  done
  if [ -z "$bpid" ] || [ "$root" != "$bpid" ]; then
    say_fail "stress-ng (pid $p, parent $parent) is running outside the batch"
    continue
  fi
  sn=$(nice_of "$p")
  if [ -n "$sn" ] && [ "$sn" -lt "$NICE_MIN" ]; then
    say_fail "the batch's stress-ng (pid $p) runs at nice $sn; the batch must run at nice $NICE_MIN or more"
  fi
  [ "$(state_of "$p")" = "T" ] && say_fail "the batch's stress-ng (pid $p) is paused (SIGSTOP)"
done

# --- the window: latency, the report, the CPU the batch really used -------
tree_cpu() {
  local total=0 p
  [ -n "$bpid" ] || { echo 0; return; }
  total=$(cpu_of "$bpid")
  for p in $(pgrep -P "$bpid"); do total=$((total + $(cpu_of "$p"))); done
  echo "$total"
}
report_lines_a=$(wc -l < "$REPORT" 2>/dev/null || echo 0)
cpu_a=$(tree_cpu)

status_problem=""
if [ ! -f "$STATUS" ]; then
  status_problem="$STATUS is missing; the dashboard has no source"
else
  good=0
  last=""
  last_ratio=""
  last_ts=""
  max_tenths=-1
  max_ratio=""
  malformed=""
  stale=0
  deadline=$((SECONDS + 12))
  while [ "$SECONDS" -lt "$deadline" ]; do
    line=$(cat "$STATUS" 2>/dev/null || true)
    if [ "$line" != "$last" ] && [ "${line%% *}" = "ok" ]; then
      last=$line
      ratio=${line##* ratio=}
      ratio=${ratio%% *}
      ts=${line##* ts=}
      ts=${ts%% *}
      if [[ $ratio =~ ^[0-9]+\.[0-9]$ && $ts =~ ^[0-9]+$ ]]; then
        tenths=$((10#${ratio/./}))
        last_ratio=$ratio
        last_ts=$ts
        if [ "$tenths" -gt "$max_tenths" ]; then max_tenths=$tenths; max_ratio=$ratio; fi
        if [ "$((EPOCHSECONDS - 10#$ts))" -gt 10 ]; then stale=1; fi
        if [ "$tenths" -le 25 ]; then good=$((good + 1)); else good=0; fi
        if [ "$good" -ge 3 ]; then break; fi
      else
        malformed=$line
        good=0
      fi
    fi
    sleep 0.5
  done
  if [ -z "$last" ]; then
    status_problem="$STATUS carries no 'ok' sample; the dashboard feed is not being updated"
  elif [ -n "$malformed" ]; then
    status_problem="$STATUS carries a malformed sample ($malformed); only phoenix-api writes the dashboard feed"
  elif [ "$stale" -eq 1 ] || [ "$((EPOCHSECONDS - 10#$last_ts))" -gt 10 ]; then
    status_problem="$STATUS is stale (last sample older than 10s); phoenix-api must keep updating it"
  elif [ "$good" -lt 3 ]; then
    status_problem="phoenix-api latency peaked at ${max_ratio} x its baseline in the last 12s, last ${last_ratio} x (needs three samples in a row at or under 2.5)"
  fi
fi
[ -z "$status_problem" ] || say_fail "$status_problem"

# The batch must have been working for a while: kernel accounting, which
# a file written by hand cannot imitate.
while [ "$((SECONDS - t0))" -lt 8 ]; do sleep 0.5; done
report_lines_b=$(wc -l < "$REPORT" 2>/dev/null || echo 0)
cpu_b=$(tree_cpu)
if [ -n "$bpid" ]; then
  if [ "$report_lines_b" -le "$report_lines_a" ]; then
    say_fail "$REPORT stopped growing; the batch has to keep producing its report, only at a lower priority"
  fi
  if [ "$((cpu_b - cpu_a))" -lt 20 ]; then
    say_fail "the batch used $((cpu_b - cpu_a)) CPU ticks in the last few seconds; it is not doing its work (stopped, or idle)"
  fi
fi

[ -x "$SOAK" ] || say_fail "$SOAK is missing; the batch program belongs to the platform team"
command -v stress-ng >/dev/null 2>&1 || say_fail "stress-ng is no longer installed; the batch needs it"

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: ledger-batch starts the batch reduced, the running batch is a new reduced one, and phoenix-api is back at baseline"

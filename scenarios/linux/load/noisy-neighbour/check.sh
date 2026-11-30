#!/usr/bin/env bash
# Grades linux/load/noisy-neighbour. Exit 0 pass, 1 fail.
# Rejects paused or orphaned stressors, anything left to relaunch them,
# a restarted or frozen phoenix-api (even one restarted with the session
# marker copied across), a dashboard feed that stopped, and a toolkit
# that went missing. The latency is not taken from the status file
# alone: the kernel's own CPU accounting has to agree that nothing
# besides phoenix-api is working the CPU, so a load that is disguised or
# a feed that is forged does not pass.
set -uo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
STATUS=/var/lib/ledger/status/api.status
SOAK=/usr/local/lib/ledger/wren-soak
# setup.sh starts phoenix-api as its very first action, within a second of
# the container coming up, and cannot return for at least nine more
# seconds (five warm-up units, one baseline sample, three slow samples).
# A phoenix-api started later than this many seconds after PID 1 is a
# restart, whatever its environment says.
START_WINDOW=5
# Share of the CPU, in percent of the observation window, that everything
# other than phoenix-api and this check may use. phoenix-api alone needs
# about a fifth of the single CPU; the host is otherwise idle.
OTHER_CPU_MAX=30

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# First character of a process's state (R, S, T, Z, ...), by pid.
state_of() {
  ps -o stat= -p "$1" 2>/dev/null | cut -c1
}

# /proc/<pid>/stat split after the bracketed command name, which may
# itself contain spaces: pf[1] is the parent pid, pf[11..14] are utime,
# stime, cutime and cstime, pf[19] the start time in ticks since boot.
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

# One line per process: pid, parent pid, CPU ticks used so far by the
# process and the children it has reaped, and its command name. PID 1
# only reaps orphans, whose whole lifetime would land on it at once, so
# it is counted for its own time alone.
snapshot() {
  local d p ticks
  for d in /proc/[0-9]*; do
    p=${d#/proc/}
    proc_stat "$p" || continue
    ticks=$((pf[11] + pf[12]))
    [ "$p" -eq 1 ] || ticks=$((ticks + pf[13] + pf[14]))
    echo "$p ${pf[1]} $ticks $(tr -d '\n' < "$d/comm" 2>/dev/null)"
  done
}

# Total CPU time of the container in nanoseconds from the cgroup the
# kernel accounts it in (v2 with cpu.stat, v1 with cpuacct), or nothing
# when neither is readable.
cgroup_ns() {
  local path f usec
  path=$(sed -n 's/^0:://p' /proc/self/cgroup 2>/dev/null | head -n1)
  f="/sys/fs/cgroup${path:-/}/cpu.stat"
  if [ -r "$f" ]; then
    usec=$(sed -n 's/^usage_usec //p' "$f" | head -n1)
    [ -n "$usec" ] && echo "$((usec * 1000))" && return 0
  fi
  for f in /sys/fs/cgroup/cpuacct/cpuacct.usage /sys/fs/cgroup/cpu,cpuacct/cpuacct.usage; do
    if [ -r "$f" ]; then
      cat "$f"
      return 0
    fi
  done
  return 1
}

tck=$(getconf CLK_TCK 2>/dev/null || echo 100)

# 3 (looked up first, the CPU accounting below needs it). The original
#   phoenix-api carries the session marker setup put in its environment,
#   and it started with the container; a copy started later by hand
#   cannot imitate that even with the marker copied across. The work
#   unit runs in a short-lived subshell that shares the marker, so the
#   oldest marked process is the one judged.
init_start=$(start_ticks 1 || echo 0)
api_pid=""
api_age=""
for p in $(pgrep -f phoenix-api); do
  [ -r "/proc/$p/environ" ] || continue
  { tr '\0' '\n' < "/proc/$p/environ"; } 2>/dev/null | grep -x "LEDGER_INSTANCE=$SEV_NONCE" >/dev/null || continue
  started=$(start_ticks "$p") || continue
  age=$(( (started - init_start) / tck ))
  if [ -z "$api_age" ] || [ "$age" -lt "$api_age" ]; then
    api_pid=$p
    api_age=$age
  fi
done

# The observation window: the dashboard feed is watched for up to 12
# seconds (samples arrive every second or so, every few seconds under
# load) until three in a row are at or under 2.5 times the baseline,
# while the kernel's CPU accounting is sampled at both ends. Watching
# first also gives a relaunched stressor time to show up in the process
# scans below.
cg_a=$(cgroup_ns || true)
snap_a=$(snapshot)
t_a=${EPOCHREALTIME/./}

status_problem=""
if [ ! -f "$STATUS" ]; then
  status_problem="$STATUS is missing; the dashboard has no source"
else
  good=0
  last=""
  last_ratio=""
  last_ts=""
  max_ratio=""
  max_tenths=-1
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
        if [ "$tenths" -gt "$max_tenths" ]; then
          max_tenths=$tenths
          max_ratio=$ratio
        fi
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

# A short window still makes the CPU figures meaningful.
while [ "$((${EPOCHREALTIME/./} - t_a))" -lt 3000000 ]; do sleep 0.5; done
snap_b=$(snapshot)
cg_b=$(cgroup_ns || true)
elapsed_us=$((${EPOCHREALTIME/./} - t_a))

# 1. The stressor. stress-ng renames its workers (stress-ng-cpu, stress-ng-vm),
#    so the parent's name and the workers' command lines are both scanned.
#    A SIGSTOPped process is still a process; only a zombie is not counted.
live=0
states=""
for p in $( { pgrep -x stress-ng; pgrep -f '^stress-ng'; } | sort -un); do
  s=$(state_of "$p")
  if [ -n "$s" ] && [ "$s" != "Z" ]; then
    live=$((live + 1))
    states="$states $s"
  fi
done
if [ "$live" -gt 0 ]; then
  say_fail "stress-ng is still running (or merely paused): $live process(es), states:$states"
fi

# 2. The harness: a shell executing the script, matched by its invocation,
#    so a pager, an editor or a shell whose command line merely mentions the
#    file is not mistaken for it. Paused counts as running. Whatever else
#    is parent to a stress-ng (a copy of the harness, a loop typed by hand)
#    is named too, because it is what brings the load back.
harness_pid=""
for p in $(pgrep -f "^([^ ]*/)?(bash|sh|dash)( -[a-zA-Z]+)* $SOAK( |$)"); do
  harness_pid=$p
  say_fail "the soak harness wren-soak is still running (pid $p, state $(state_of "$p")); it will restart stress-ng"
  break
done
named=" ${harness_pid:-0} 1 "
for p in $(pgrep -x stress-ng); do
  proc_stat "$p" || continue
  parent=${pf[1]}
  case "$named" in *" $parent "*) continue ;; esac
  pcomm=$(tr -d '\n' < "/proc/$parent/comm" 2>/dev/null)
  case "$pcomm" in
    bash|sh|dash)
      named="$named$parent "
      say_fail "stress-ng (pid $p) was started by pid $parent ($(ps -o args= -p "$parent" 2>/dev/null)), which is in a position to start it again; deal with that first"
      ;;
  esac
done

# 3. Verdict on the original phoenix-api found above.
if [ -z "$api_pid" ]; then
  say_fail "the original phoenix-api is gone (restarted or stopped); it had to keep running without a restart"
elif [ "$api_age" -gt "$START_WINDOW" ]; then
  say_fail "phoenix-api (pid $api_pid) was started ${api_age}s after the container came up, so it is a restart, not the original instance; it had to keep running without a restart"
elif [ "$(state_of "$api_pid")" = "T" ]; then
  say_fail "phoenix-api (pid $api_pid) is frozen in state T; it had to keep running"
fi

# 4. Where the CPU went during the window. Every process is attributed to
#    phoenix-api's tree, to this check's own tree, or to "other"; the
#    container total comes from the cgroup when the kernel offers it, so
#    short-lived processes count as well, and from the per-process sums
#    otherwise. The status file is writable by anyone, these figures are
#    not.
declare -A ppid_of cpu_a cpu_b comm_of
while read -r p pp c name; do
  ppid_of[$p]=$pp
  cpu_a[$p]=$c
  comm_of[$p]=$name
done <<< "$snap_a"
while read -r p pp c name; do
  ppid_of[$p]=$pp
  cpu_b[$p]=$c
  comm_of[$p]=$name
done <<< "$snap_b"
# Prints api, self or other for a pid by walking up its parents.
tree_of() {
  local p=$1 n=0
  while [ -n "$p" ] && [ "$p" -gt 1 ] && [ "$n" -lt 64 ]; do
    if [ -n "$api_pid" ] && [ "$p" = "$api_pid" ]; then echo api; return; fi
    if [ "$p" = "$$" ]; then echo self; return; fi
    p=${ppid_of[$p]:-}
    n=$((n + 1))
  done
  echo other
}
own=0
other=0
others=""
for p in "${!cpu_b[@]}"; do
  d=$(( ${cpu_b[$p]} - ${cpu_a[$p]:-0} ))
  [ "$d" -ge 0 ] || d=0
  case "$(tree_of "$p")" in
    api|self) own=$((own + d)) ;;
    other)
      other=$((other + d))
      [ "$d" -gt 0 ] && others="$others$d ${comm_of[$p]} pid $p"$'\n'
      ;;
  esac
done
other_us=$((other * 1000000 / tck))
if [ -n "$cg_a" ] && [ -n "$cg_b" ]; then
  total_us=$(( (cg_b - cg_a) / 1000 ))
  # A reading above what one CPU can deliver is not this container's.
  if [ "$total_us" -le "$((elapsed_us * 3 / 2))" ]; then
    other_us=$((total_us - own * 1000000 / tck))
    [ "$other_us" -ge 0 ] || other_us=0
  fi
fi
pct=$((other_us * 100 / elapsed_us))
[ "$pct" -le 100 ] || pct=100
if [ "$pct" -gt "$OTHER_CPU_MAX" ]; then
  top3=$(printf '%s' "$others" | sort -rn | head -n 3 | sed 's/^[0-9]* //' | paste -sd, - | sed 's/,/, /g')
  if [ -z "$top3" ]; then
    top3="no long-lived process stands out, so it is coming from short-lived ones; ps and top show who starts them"
  fi
  say_fail "something other than phoenix-api used ${pct}% of the CPU over the last $((elapsed_us / 1000000))s ($top3); the load has to be gone, not disguised"
fi

# 5. The dashboard feed, judged above.
if [ -n "$status_problem" ]; then
  say_fail "$status_problem"
fi

# 6. The capacity team's toolkit stays installed.
if ! command -v stress-ng >/dev/null 2>&1; then
  say_fail "stress-ng is no longer installed; the capacity team needs it next week"
fi
if [ ! -x "$SOAK" ]; then
  say_fail "$SOAK is missing or not executable; the harness belongs to the capacity team"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the soak load is gone for good, phoenix-api is back at baseline and still the original instance"

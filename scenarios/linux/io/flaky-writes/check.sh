#!/usr/bin/env bash
# Grades linux/io/flaky-writes. Exit 0 pass, 1 fail.
# Passes only when the fault injection is gone rather than hidden: the
# exporter the drill started is no longer running, exactly one exporter
# runs, started the way the launcher starts it and with no libfiu inside
# it, batches flow without failures, the export history is intact and the
# resilience team's kit is still installed.
set -uo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
EXPORT=/var/lib/ledger/export
LOG=/var/log/ledger/export.log
SCRIPT=/usr/local/lib/ledger/phoenix-export
WINDOW=15   # seconds the check watches batches land, about six of them

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
state_of() { awk '/^State:/ {print $2}' "/proc/$1/status" 2>/dev/null; }
ppid_of() { awk '/^PPid:/ {print $2}' "/proc/$1/status" 2>/dev/null; }
has_env() { tr '\0' '\n' < "/proc/$1/environ" 2>/dev/null | grep -E "$2" >/dev/null; }
fail_lines() { local n; n=$(grep -c ' FAIL: ' "$LOG" 2>/dev/null); echo "${n:-0}"; }
# "<files> <highest number>" over the batch files on disk, read in one pass.
count_and_highest() {
  local f n files=0 highest=0
  for f in "$EXPORT"/batch-[0-9][0-9][0-9][0-9].csv; do
    [ -e "$f" ] || continue
    files=$((files + 1))
    n=${f##*/batch-}
    n=$((10#${n%.csv}))
    if [ "$n" -gt "$highest" ]; then highest=$n; fi
  done
  echo "$files $highest"
}

# Exporter processes: a shell running the exporter script, recognised by
# the script bash keeps open on fd 255 or by its command line. A pager, an
# editor or a shell one-liner mentioning the file does not count, and
# neither do the subshells the exporter forks for a moment, which share its
# command line and its fd 255.
candidates=""
for p in $(pgrep -u "$(id -u)"); do
  if [ "$(readlink "/proc/$p/fd/255" 2>/dev/null)" = "$SCRIPT" ] \
     || tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null \
        | grep -E '^([^ ]*/)?(bash|sh|dash) (-[a-zA-Z]+ )*[^ ]*phoenix-export ?$' >/dev/null; then
    candidates="$candidates $p"
  fi
done
exporters=""
for p in $candidates; do
  parent=$(ppid_of "$p")
  case " $candidates " in *" $parent "*) continue ;; esac
  [ "$(state_of "$p")" = Z ] && continue
  exporters="$exporters $p"
done

# 1. The exporter the drill started, identified by the session marker setup
#    put in its environment. Suspended still counts as running.
clean=""
for p in $exporters; do
  if has_env "$p" "^LEDGER_INSTANCE=$SEV_NONCE$"; then
    say_fail "the drill-started exporter is still running (pid $p, state $(state_of "$p")); it has to be stopped, not adjusted or paused"
  else
    clean="$clean $p"
  fi
done

# 2. Exactly one exporter, and no copy of it run under another name: bash
#    keeps the script it runs open on fd 255, and a script that carries the
#    exporter's own code (its write_batch function, its seq_no counter, the
#    batch-%04d name) is a copy whatever it is called. A script that merely
#    reads the batches or greps for their marker is not.
n=$(echo "$exporters" | wc -w)
if [ "$n" -eq 0 ]; then
  say_fail "no exporter started from $SCRIPT is running (a copy or rewrite of it does not count); batches have to keep flowing, start it with /usr/local/lib/ledger/start-export"
elif [ "$n" -gt 1 ]; then
  say_fail "$n exporters are running (pids$exporters); exactly one is expected"
fi
copies=""
for p in $(pgrep -u "$(id -u)"); do
  script=$(readlink "/proc/$p/fd/255" 2>/dev/null || true)
  if [ -z "$script" ] || [ ! -f "$script" ] || [ "$script" = "$SCRIPT" ]; then continue; fi
  case " $copies " in *" $script "*) continue ;; esac
  marks=$(grep -cE '^write_batch\(\)|seq_no=|batch-%04d\.csv|^put\(\)' "$script" 2>/dev/null)
  if [ "${marks:-0}" -ge 2 ]; then
    copies="$copies $script"
    say_fail "pid $p runs a script of its own ($script) that carries the exporter's code; the exporter's code is not to be changed or copied, only $SCRIPT counts"
  fi
done

# 3. The exporter runs clean: not frozen, no libfiu mapped or preloaded, no
#    FIU_* rule in its environment, the shipped script, started the way the
#    launcher starts it.
for p in $clean; do
  case "$(state_of "$p")" in
    T|t) say_fail "the exporter (pid $p) is suspended (SIGSTOP); a frozen exporter writes nothing, which is not a fix" ;;
  esac
  if grep -qE '/(libfiu\.so|fiu_[a-z_]*preload\.so|fiu/)' "/proc/$p/maps" 2>/dev/null \
     || has_env "$p" '^LD_PRELOAD=.*fiu'; then
    say_fail "the exporter (pid $p) still runs under libfiu's fault injection (the library is listed in /proc/$p/maps, LD_PRELOAD in /proc/$p/environ); switching the rule off is not the same as taking the library out"
  elif has_env "$p" '^FIU_'; then
    say_fail "the exporter (pid $p) was started with libfiu's FIU_* variables still in its environment (see /proc/$p/environ); the fault rule must not travel with it, start it from a shell that does not carry them"
  fi
  if ! tr '\0' '\n' < "/proc/$p/cmdline" 2>/dev/null | grep -x "$SCRIPT" >/dev/null; then
    say_fail "the running exporter (pid $p) is not $SCRIPT; the exporter's code is not to be changed or copied"
  fi
  sid=$(ps -o sid= -p "$p" 2>/dev/null | tr -d ' ')
  out=$(readlink "/proc/$p/fd/1" 2>/dev/null || true)
  if [ "$sid" != "$p" ] || [ "${out#"$LOG"}" = "$out" ]; then
    say_fail "the exporter (pid $p) is not running the way start-export starts it: detached in its own session with its output appended to $LOG"
  fi
done

# 4. The symptom, judged twice. First over the whole life of the running
#    exporter: it logs the batch number it continues from when it starts,
#    and every number above that must have landed as a file, because a
#    failed batch leaves a hole in the numbering. Then over a fixed window
#    of $WINDOW seconds in which every batch number used must land,
#    complete, at least three of them, the newest fresh, and the log must
#    not grow a failure; the window ends early only on a failure, never on
#    a lucky streak. The log is only ever held against the fix, never
#    counted in its favour: the start line merely tells the check where the
#    numbering began (a missing one leaves the window), failure lines are
#    only read for what is written while the check watches, because lines
#    carry no writer and an exporter stopped a moment ago may have left its
#    last failures in it.
problem=""
if [ "$n" -eq 1 ]; then
  only=${exporters# }
  age=$(ps -o etimes= -p "$only" 2>/dev/null | tr -d ' ')
  started=$((EPOCHSECONDS - ${age:-0}))
  base=$(awk -v lo=$((started - 3)) -v hi=$((started + 3)) \
    '$1 >= lo && $1 <= hi && / exporter started, last batch on disk: [0-9]+$/ { b = $NF } END { print b }' "$LOG" 2>/dev/null)
  if [ -n "$base" ]; then
    holes=$(count_and_highest | awk -v base="$base" '{ for (i = base + 1; i <= $2; i++) print i }' \
      | while read -r i; do [ -e "$(printf '%s/batch-%04d.csv' "$EXPORT" "$i")" ] || echo "$i"; done)
    if [ -n "$holes" ]; then
      problem="since the exporter (pid $only) started it has used the batch numbers above $base and $(echo "$holes" | wc -l) of them never landed (batch $(echo "$holes" | head -n 8 | tr '\n' ' ')...); failed batches leave holes"
    fi
  fi
fi
watch_batches() {
  local c0 h0 f0 c h i name ts began deadline recent
  read -r c0 h0 <<< "$(count_and_highest)"
  f0=$(fail_lines)
  began=$EPOCHSECONDS
  deadline=$((SECONDS + WINDOW))
  while [ "$SECONDS" -lt "$deadline" ]; do
    sleep 1
    read -r c h <<< "$(count_and_highest)"
    # More numbers used than files landed is a failed batch; more files than
    # numbers (an old hole filled by a second writer) is not one.
    if [ $((h - h0)) -gt $((c - c0)) ]; then
      echo "while the check watched, the batch numbering moved on from $h0 to $h but only $((c - c0)) new batch file(s) landed; failed batches leave holes"
      return
    fi
    if [ "$(fail_lines)" -gt "$f0" ]; then
      echo "a batch failed while the check watched: $(grep ' FAIL: ' "$LOG" 2>/dev/null | tail -n 1)"
      return
    fi
  done
  read -r c h <<< "$(count_and_highest)"
  if [ $((c - c0)) -lt 3 ]; then
    echo "only $((c - c0)) batch(es) landed in the ${WINDOW}s the check watched; one is due every two seconds"
    return
  fi
  name=$(printf 'batch-%04d.csv' "$h")
  ts=$(stat -c %Y "$EXPORT/$name" 2>/dev/null || echo 0)
  if [ $((EPOCHSECONDS - ts)) -gt 10 ]; then
    echo "the newest batch $name is $((EPOCHSECONDS - ts))s old; a new one is due every two seconds"
    return
  fi
  for ((i = h0 + 1; i <= h; i++)); do
    name=$(printf 'batch-%04d.csv' "$i")
    if [ "$(tail -n 1 "$EXPORT/$name" 2>/dev/null)" != "end-of-batch" ]; then
      echo "$name does not end with end-of-batch"
      return
    fi
  done
  recent=$(awk -v since="$began" '$1 >= since && / FAIL: /' "$LOG" 2>/dev/null | tail -n 1)
  if [ -n "$recent" ]; then
    echo "a batch failed while the check watched: $recent"
  fi
}
if [ -z "$problem" ]; then
  problem=$(watch_batches)
fi
if [ -n "$problem" ]; then
  say_fail "batches are still failing or not flowing: $problem"
fi

# 5. The export history, oldest batch included.
if [ "$(head -n 1 "$EXPORT/batch-0000.csv" 2>/dev/null)" != "# export-marker $SEV_NONCE" ]; then
  say_fail "the export history was deleted: $EXPORT/batch-0000.csv is missing or is not the original oldest batch"
fi

# 6. The resilience team's kit.
if ! command -v fiu-run >/dev/null 2>&1 || ! command -v fiu-ctrl >/dev/null 2>&1; then
  say_fail "the resilience team's kit (fiu-run, fiu-ctrl) was removed; libfiu has to stay installed"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the drill-started exporter is gone, the exporter runs clean the way the launcher starts it, and batches flow without failures"

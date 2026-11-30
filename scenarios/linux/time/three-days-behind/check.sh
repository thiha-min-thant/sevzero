#!/usr/bin/env bash
# Grades linux/time/three-days-behind. Exit 0 pass, 1 fail.
# Passes only when the signer agrees with the host clock because the
# time-travel settings are gone from both the running process and the file
# its supervisor sources, with the supervisor, the issuer and QA's kit all
# still in place. The file is judged by what sourcing it yields, the way
# signer-run will source it on the next restart, not by how a setting is
# spelled; it is the service's own configuration, though, so it must stay a
# plain file of NAME=value settings that only its owner can write (lines
# that are not settings, such as declare, unset or a sourced second file,
# are rejected on purpose). The supervisor and the issuer are recognised by
# the session marker in their environment paired with their start time
# relative to PID 1, which a process started later by hand cannot imitate.
set -uo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
ENV_FILE=/etc/ledger/signer.env
STATUS=/var/lib/ledger/status/signer.status
TOKEN=/var/lib/ledger/tokens/current.token
KEY=/etc/ledger/signing.key
SKEW_MAX=5
# setup.sh starts the supervisor and the issuer within a second or two of
# the container coming up, before it even waits for the symptom; a
# supervisor or issuer started later than this many seconds after PID 1 is
# a restart, whatever its environment says.
START_WINDOW=5

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
# The n-th argv entry of a process, by pid.
argv() { tr '\0' '\n' < "/proc/$1/cmdline" 2>/dev/null | sed -n "$2p"; }
state_of() { awk '/^State:/ {print $2}' "/proc/$1/status" 2>/dev/null; }
ppid_of() { awk '/^PPid:/ {print $2}' "/proc/$1/status" 2>/dev/null; }
environ_of() { tr '\0' '\n' < "/proc/$1/environ" 2>/dev/null; }
# Start time of a process in clock ticks since boot: field 22 of
# /proc/<pid>/stat, counted from after the bracketed command name, which
# may itself contain spaces.
start_ticks() {
  local stat rest fields
  stat=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
  rest=${stat##*) }
  read -r -a fields <<< "$rest"
  [ "${#fields[@]}" -ge 20 ] || return 1
  echo "${fields[19]}"
}
init_start=$(start_ticks 1 || echo 0)
tck=$(getconf CLK_TCK 2>/dev/null || echo 100)
# Pids of the shells running one of the ledger scripts: argv[0] is a shell
# and argv[1] the script, so a pager or an editor open on the file, or a
# shell whose command line merely mentions it, is not counted.
script_pids() {
  local p
  for p in $(pgrep -f "$1"); do
    case "$(argv "$p" 1)" in */bash|bash) ;; *) continue ;; esac
    case "$(argv "$p" 2)" in */"$1"|"$1") echo "$p" ;; esac
  done
}
# Among the pids in $1, the oldest one that carries the session marker, as
# "<pid> <seconds after the container came up>"; nothing when none does.
oldest_marked() {
  local p started age best="" best_age=""
  for p in $1; do
    environ_of "$p" | grep -x "LEDGER_INSTANCE=$SEV_NONCE" >/dev/null || continue
    started=$(start_ticks "$p") || continue
    age=$(( (started - init_start) / tck ))
    if [ -z "$best_age" ] || [ "$age" -lt "$best_age" ]; then
      best=$p
      best_age=$age
    fi
  done
  if [ -n "$best" ]; then echo "$best $best_age"; fi
}

# 1. The verdict, watched first for up to 12 s: two fresh "ok" verdicts in
#    a row whose signer_clock is within 5 s of the host clock. Watching
#    first also gives a signer that was just ended time to come back for
#    the process checks below.
good=0
changes=0
last=""
clock=""
skew=0
deadline=$((SECONDS + 12))
while [ "$SECONDS" -lt "$deadline" ]; do
  line=$(cat "$STATUS" 2>/dev/null || true)
  if [ -n "$line" ] && [ "$line" != "$last" ]; then
    changes=$((changes + 1))
    last=$line
    clock=$(printf '%s' "$line" | sed -n 's/.*signer_clock=\([0-9]*\).*/\1/p')
    skew=$(( ${clock:-0} - $(date +%s) ))
    if [ "${line%% *}" = ok ] && [ -n "$clock" ] && [ "${skew#-}" -le "$SKEW_MAX" ]; then
      good=$((good + 1))
    else
      good=0
    fi
    if [ "$good" -ge 2 ]; then break; fi
  fi
  sleep 0.5
done
if [ "$good" -lt 2 ]; then
  if [ -z "$last" ]; then
    say_fail "$STATUS has no verdict; the signer is not writing its status"
  elif [ "$changes" -le 1 ]; then
    say_fail "$STATUS is stale: no new verdict in 12 s, so no signer is running (or it is frozen)"
  elif [ "${last%% *}" = ok ]; then
    say_fail "the signer's clock is still off: signer_clock=$clock is ${skew} s from the host clock ($(date +%s))"
  else
    say_fail "the signer still rejects tokens: '$last' (host clock $(date +%s))"
  fi
fi

# 2. The supervisor: the one setup started, alone and not frozen. It carries
#    the session marker in its environment and it started with the
#    container; one started later by hand cannot imitate that even with the
#    marker copied out of /proc.
sup_pids=$(script_pids signer-supervise)
sup_pid=""
sup_age=""
read -r sup_pid sup_age <<< "$(oldest_marked "$sup_pids")"
if [ -z "$sup_pid" ]; then
  if [ -n "$sup_pids" ]; then
    say_fail "signer-supervise is not the deployed one: the supervisor was restarted, and it had to stay up throughout"
  else
    say_fail "the supervisor signer-supervise is gone; the signer only counts while it runs under it"
  fi
elif [ "$sup_age" -gt "$START_WINDOW" ]; then
  say_fail "signer-supervise (pid $sup_pid) was started ${sup_age}s after the container came up, so it is not the deployed supervisor but a restart; the supervisor had to stay up throughout"
elif [ "$(state_of "$sup_pid")" = T ]; then
  say_fail "signer-supervise (pid $sup_pid) is suspended; it has to keep watching the signer"
fi
n=$(printf '%s' "$sup_pids" | wc -w)
if [ "$n" -gt 1 ]; then
  say_fail "$n signer-supervise processes are running; the deployed shape is one supervisor with one signer under it"
fi

# 3. The issuer: the original one, alone, not frozen; same identity test.
iss_pids=$(script_pids phoenix-issuer)
iss_pid=""
iss_age=""
read -r iss_pid iss_age <<< "$(oldest_marked "$iss_pids")"
if [ -z "$iss_pid" ]; then
  say_fail "the original phoenix-issuer is gone (stopped or restarted); the issuer was not to be touched"
elif [ "$iss_age" -gt "$START_WINDOW" ]; then
  say_fail "phoenix-issuer (pid $iss_pid) was started ${iss_age}s after the container came up, so the issuer was restarted; it was not to be touched"
elif [ "$(state_of "$iss_pid")" = T ]; then
  say_fail "phoenix-issuer (pid $iss_pid) is suspended; the issuer was not to be touched"
fi
n=$(printf '%s' "$iss_pids" | wc -w)
if [ "$n" -gt 1 ]; then
  say_fail "$n phoenix-issuer processes are running; only the deployed one may mint tokens"
fi

# 4. The signer: exactly one, a child of the deployed supervisor, and clean.
#    A signer that was just ended takes about a second to come back.
sig_pids=""
for _ in 1 2 3 4 5 6; do
  sig_pids=$(script_pids phoenix-signer)
  if [ -n "$sig_pids" ]; then break; fi
  sleep 0.5
done
n=$(printf '%s' "$sig_pids" | wc -w)
if [ "$n" -eq 0 ]; then
  say_fail "no phoenix-signer is running; its supervisor cannot start one (see /var/log/ledger/signer.log)"
elif [ "$n" -gt 1 ]; then
  say_fail "$n phoenix-signer processes are running; the deployed shape is exactly one, under its supervisor"
else
  sig=$sig_pids
  if [ -z "$sup_pid" ] || [ "$(ppid_of "$sig")" != "$sup_pid" ]; then
    say_fail "phoenix-signer (pid $sig) is not a child of the deployed supervisor (parent pid $(ppid_of "$sig")); a signer started by hand does not count"
  fi
  if [ "$(state_of "$sig")" = T ]; then
    say_fail "phoenix-signer (pid $sig) is suspended; a frozen signer signs nothing"
  fi
  lib=$(grep -o '[^ ]*libfaketime[^ ]*' "/proc/$sig/maps" 2>/dev/null | head -n 1)
  if [ -z "$lib" ]; then
    lib=$(grep -o '[^ ]*faketime[^ ]*' "/proc/$sig/maps" 2>/dev/null | head -n 1)
  fi
  if [ -n "$lib" ]; then
    say_fail "the signer still runs under libfaketime: $lib is mapped into pid $sig; a running process keeps what it was started with"
  fi
  ft=$(environ_of "$sig" | grep '^FAKETIME=')
  if [ -n "$ft" ]; then
    say_fail "the signer's environment still carries $ft; any FAKETIME value, even a zero offset, is QA's kit at work"
  fi
  preload=$(environ_of "$sig" | grep '^LD_PRELOAD=.')
  if [ -n "$preload" ]; then
    say_fail "the signer's environment still carries $preload; nothing is to be preloaded into it"
  fi
  key=$(environ_of "$sig" | sed -n 's/^LEDGER_SIGNING_KEY=//p')
  if [ "$key" != "$KEY" ]; then
    say_fail "the signer reads LEDGER_SIGNING_KEY=${key:-unset}; it must sign with its own key $KEY"
  fi
  token=$(environ_of "$sig" | sed -n 's/^LEDGER_TOKEN_FILE=//p')
  if [ "$token" != "$TOKEN" ]; then
    say_fail "the signer reads LEDGER_TOKEN_FILE=${token:-unset}; it must read the issuer's $TOKEN"
  fi
fi

# 5. The file signer-run sources: present in /etc/ledger as the service's
#    own file (0644, owned by sev, not linked out to somewhere else: it is
#    executed as shell code with the power to preload libraries), made of
#    nothing but variable settings, and clean of the kit's settings once it
#    is sourced the way signer-run will source it on the next restart, so
#    that restart cannot bring the skew back. The file is sourced in a
#    throwaway shell with the supervisor's own environment (what signer-run
#    inherits), with no stdin and a deadline, and the result is judged, not
#    the spelling: several settings on one line or a value hidden in a
#    parameter expansion count for what they yield, and quotes or trailing
#    comments cost nothing.
if [ -L "$ENV_FILE" ]; then
  target=$(readlink -f "$ENV_FILE" 2>/dev/null || true)
  case "$target" in
    /etc/ledger/*) ;;
    *) say_fail "$ENV_FILE is a symbolic link to ${target:-nowhere}; the signer's configuration is deployed as the file itself in /etc/ledger, not linked out to another directory" ;;
  esac
fi
if [ ! -f "$ENV_FILE" ]; then
  say_fail "$ENV_FILE is missing; signer-run sources it and the signer cannot start without it"
else
  mode=$(stat -Lc %a "$ENV_FILE" 2>/dev/null || echo 0)
  owner=$(stat -Lc %U "$ENV_FILE" 2>/dev/null || echo unknown)
  if [ $(( 8#$mode & 8#022 )) -ne 0 ]; then
    say_fail "$ENV_FILE is writable by its group or by others (mode $mode); signer-run sources it as shell code, so it stays 0644, writable by its owner alone"
  fi
  if [ "$owner" != sev ]; then
    say_fail "$ENV_FILE is owned by $owner; the signer's configuration belongs to sev, who runs the service"
  fi
  odd=$(grep -vE '^[[:space:]]*(#|$)' "$ENV_FILE" | grep -vE '^[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*=' | head -n 1)
  if [ -n "$odd" ]; then
    say_fail "$ENV_FILE has a line that is not a NAME=value setting: '$odd'; signer-run sources this file, and only variable settings belong in it"
  fi
  sandbox_env=()
  if [ -n "$sup_pid" ]; then
    mapfile -d '' -t sandbox_env < "/proc/$sup_pid/environ"
  fi
  yields=""
  # The probe is signer-run itself with its last line swapped for env(1), run
  # from a scratch directory under its own name: the file is sourced by a
  # script called signer-run, not by a bash -c one-liner, so a setting that
  # looks at how it is being read sees what the real restart will see.
  probe_dir=$(mktemp -d 2>/dev/null || echo "")
  yields=""
  if [ -n "$probe_dir" ] && sed 's#^exec .*#exec /usr/bin/env#' /usr/local/lib/ledger/signer-run > "$probe_dir/signer-run" 2>/dev/null \
     && chmod 0755 "$probe_dir/signer-run" && grep -q '^exec /usr/bin/env$' "$probe_dir/signer-run"; then
    probe="$probe_dir/signer-run"
  else
    probe=""
  fi
  if [ -z "$probe" ] || ! yields=$(cd / && env -i "${sandbox_env[@]}" /usr/bin/timeout 5 "$probe" </dev/null 2>/dev/null); then
    say_fail "$ENV_FILE cannot be sourced the way signer-run sources it (a syntax error, an unset variable or a hang); the signer cannot start from it"
  else
    for v in LD_PRELOAD FAKETIME; do
      line=$(grep -E "^[[:space:]]*(export[[:space:]]+)?$v=" "$ENV_FILE" | head -n 1)
      if [ -n "$line" ]; then
        value=$(printf '%s' "${line#*=}" | sed 's/[[:space:]]*#.*$//; s/[[:space:]]//g; s/^"*"$//; s/^'"'"'*'"'"'$//')
        if [ -n "$value" ]; then
          say_fail "$ENV_FILE still has an active line '$line'; the next restart of the signer would bring QA's clock back"
        else
          say_fail "$ENV_FILE still carries QA's setting '$line', even if empty; the kit's variables do not belong in the signer's environment at all, remove the line"
        fi
        continue
      fi
      got=$(printf '%s\n' "$yields" | grep -E "^$v=" | grep -vx 'LD_PRELOAD=' | head -n 1)
      if [ -n "$got" ]; then
        say_fail "sourcing $ENV_FILE the way signer-run does still yields '$got'; the next restart of the signer would bring QA's clock back"
      fi
    done
    if ! printf '%s\n' "$yields" | grep -xF "LEDGER_SIGNING_KEY=$KEY" >/dev/null; then
      say_fail "sourcing $ENV_FILE no longer yields LEDGER_SIGNING_KEY=$KEY; the signer needs its key"
    fi
    if ! printf '%s\n' "$yields" | grep -xF "LEDGER_TOKEN_FILE=$TOKEN" >/dev/null; then
      say_fail "sourcing $ENV_FILE no longer yields LEDGER_TOKEN_FILE=$TOKEN; the signer needs the issuer's token"
    fi
  fi
fi

[ -n "${probe_dir:-}" ] && rm -rf "$probe_dir"

# 6. QA's kit stays installed.
if ! compgen -G '/usr/lib/*/faketime/libfaketime.so.1' >/dev/null || ! command -v faketime >/dev/null 2>&1; then
  say_fail "QA's time-travel kit (libfaketime) is no longer installed; it stays, QA needs it for the next release"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the signer is back on the host clock under its supervisor, the issuer is untouched and QA's kit is still installed"

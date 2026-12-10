#!/usr/bin/env bash
# Grades linux/files/build-config-links. Exit 0 pass, 1 fail.
# Never modifies the environment; prints one actionable FAIL line per problem.
set -uo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

V14=/etc/ledger/releases/v1.4
V15=/etc/ledger/releases/v1.5
SHARED=/var/lib/ledger/shared/routing.table
CURRENT=/etc/ledger/current
STATUS=/var/lib/ledger/status/gateway.status
START_WINDOW=10

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# 1. Verify original phoenix-gateway process (nonce + start ticks near PID 1 + state + single instance).
start_ticks() { awk '{ sub(/.*\) /, ""); print $20 }' "/proc/$1/stat" 2>/dev/null; }
tck=$(getconf CLK_TCK)
init_start=$(start_ticks 1)

gw_pid=""
gw_count=0
for p in $(pgrep -f '^([^ ]*/)?bash /usr/local/lib/ledger/phoenix-gateway$' || true); do
  gw_count=$((gw_count + 1))
  if tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | grep -x "PHOENIX_GW_INSTANCE=$SEV_NONCE" >/dev/null; then
    age=$(( ($(start_ticks "$p") - init_start) / tck ))
    if [ "$age" -le "$START_WINDOW" ]; then
      gw_pid=$p
    else
      say_fail "phoenix-gateway (pid $p) was started ${age}s after container boot (a restart); reload it with SIGHUP instead of restarting"
    fi
  fi
done

if [ "$gw_count" -gt 1 ]; then
  say_fail "found $gw_count phoenix-gateway instances running; keep only the original daemon"
fi
if [ -z "$gw_pid" ]; then
  say_fail "the original phoenix-gateway daemon is missing; reload it with SIGHUP instead of killing or restarting it"
  exit 1
fi

case "$(awk '/^State:/ {print $2}' "/proc/$gw_pid/status" 2>/dev/null)" in
  T|t) say_fail "phoenix-gateway (pid $gw_pid) is suspended (SIGSTOP); resume and reload it cleanly" ;;
esac

env_val() {
  tr '\0' '\n' < "/proc/$gw_pid/environ" 2>/dev/null | sed -n "s/^$1=//p"
}

want_v14_sha=$(env_val LEDGER_V14_SHA)
want_v15_sha=$(env_val LEDGER_V15_SHA)
want_routing_sha=$(env_val LEDGER_ROUTING_SHA)
want_routing_inode=$(env_val LEDGER_ROUTING_INODE)

# 2. Collateral intact: v1.4, v1.5 gateway.conf, and shared routing.table.
check_regular_sha() {
  local path=$1 want=$2
  if [ -L "$path" ] || [ ! -f "$path" ]; then
    say_fail "$path is missing or replaced; leave release configs and shared data intact"
    return
  fi
  local got
  got=$(sha256sum "$path" 2>/dev/null | awk '{print $1}')
  if [ "$got" != "$want" ]; then
    say_fail "$path was modified; leave release configs and shared data intact"
  fi
}

check_regular_sha "$V14/gateway.conf" "$want_v14_sha"
check_regular_sha "$V15/gateway.conf" "$want_v15_sha"
check_regular_sha "$SHARED" "$want_routing_sha"

if [ -f "$SHARED" ] && [ ! -L "$SHARED" ]; then
  got_shared_inode=$(stat -c %i "$SHARED")
  if [ "$got_shared_inode" != "$want_routing_inode" ]; then
    say_fail "$SHARED inode changed (was $want_routing_inode, now $got_shared_inode); leave the shared routing table in place"
  fi
fi

# 3. Verify hard link at /etc/ledger/releases/v1.5/routing.table.
V15_RT="$V15/routing.table"
if [ -L "$V15_RT" ]; then
  say_fail "$V15_RT is a symbolic link; create a hard link to $SHARED instead"
elif [ ! -f "$V15_RT" ]; then
  say_fail "$V15_RT is missing; create a hard link to $SHARED"
else
  got_v15_inode=$(stat -c %i "$V15_RT")
  got_v15_nlink=$(stat -c %h "$V15_RT")
  if [ "$got_v15_inode" != "$want_routing_inode" ]; then
    say_fail "$V15_RT has inode $got_v15_inode (expected $want_routing_inode); it looks like a copy rather than a hard link to $SHARED"
  fi
  if [ "$got_v15_nlink" -lt 2 ]; then
    say_fail "$V15_RT link count is $got_v15_nlink; expected at least 2 hard links"
  fi
fi

# 4. Verify /etc/ledger/current is a symbolic link resolving to /etc/ledger/releases/v1.5.
if [ ! -L "$CURRENT" ]; then
  say_fail "$CURRENT is not a symbolic link; keep it as a symlink pointing to $V15"
else
  resolved=$(readlink -f "$CURRENT" 2>/dev/null || true)
  if [ "$resolved" != "$V15" ]; then
    say_fail "$CURRENT resolves to '${resolved:-<broken>}', expected '$V15'"
  fi
fi

# 5. Verify phoenix-gateway reloaded v1.5 and actively updates gateway.status.
read_kv() {
  sed -n "s/^$1=//p" "$STATUS" 2>/dev/null | head -n 1
}

if [ ! -f "$STATUS" ]; then
  say_fail "$STATUS is missing"
else
  s1_pid=$(read_kv pid)
  s1_rel=$(read_kv release)
  s1_sha=$(read_kv routing_sha)
  s1_ts=$(read_kv ts)

  sleep 2

  s2_pid=$(read_kv pid)
  s2_rel=$(read_kv release)
  s2_sha=$(read_kv routing_sha)
  s2_rel_cnt=$(read_kv reloads)
  s2_ts=$(read_kv ts)

  if [ "$s1_pid" != "$gw_pid" ] || [ "$s2_pid" != "$gw_pid" ]; then
    say_fail "$STATUS pid (${s2_pid:-none}) does not match original phoenix-gateway pid $gw_pid"
  fi
  if [ -z "$s1_ts" ] || [ -z "$s2_ts" ] || [ "$s2_ts" -le "$s1_ts" ]; then
    say_fail "$STATUS timestamp is not advancing (ts $s1_ts -> $s2_ts); phoenix-gateway must be alive and updating status"
  fi
  if [ "${s2_rel_cnt:-0}" -lt 1 ]; then
    say_fail "phoenix-gateway has not reloaded yet (reloads=${s2_rel_cnt:-0}); send SIGHUP to pid $gw_pid"
  fi
  if [ "$s1_rel" != "v1.5" ] || [ "$s2_rel" != "v1.5" ]; then
    say_fail "phoenix-gateway reports release '${s2_rel:-none}' instead of 'v1.5'; point $CURRENT at $V15 and send SIGHUP"
  fi
  if [ "$s1_sha" != "$want_routing_sha" ] || [ "$s2_sha" != "$want_routing_sha" ]; then
    say_fail "phoenix-gateway routing_sha does not match $SHARED; link routing.table into $V15 and send SIGHUP"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: v1.5 symlink and hard-linked routing.table are active on phoenix-gateway (pid $gw_pid) via SIGHUP reload"

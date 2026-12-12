#!/usr/bin/env bash
set -uo pipefail

FAIL=0
say_fail() {
  echo "FAIL: $*"
  FAIL=1
}

instance_of() {
  printf '%s:linux/systemd/failed-service-unit' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

# 1. Collateral integrity: worker script and env file must be untouched
expected_env=$(cat <<EOF
LEDGER_QUEUE_DIR=/var/lib/ledger/queue
LEDGER_STATUS_FILE=/var/lib/ledger/status/worker.status
LEDGER_INSTANCE=${INST}
EOF
)
if [[ ! -f /etc/ledger/worker.env ]]; then
  say_fail "/etc/ledger/worker.env is missing"
elif [[ "$(cat /etc/ledger/worker.env 2>/dev/null || true)" != "$expected_env" ]]; then
  say_fail "/etc/ledger/worker.env was modified"
fi

expected_bin=$(cat <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if [[ $# -gt 0 ]]; then
  echo "phoenix-worker: unknown argument: $1" >&2
  exit 2
fi

if [[ -z "${LEDGER_QUEUE_DIR:-}" || -z "${LEDGER_STATUS_FILE:-}" || -z "${LEDGER_INSTANCE:-}" ]]; then
  echo "phoenix-worker: required LEDGER_* environment variables are missing" >&2
  exit 3
fi

mkdir -p "$(dirname "$LEDGER_STATUS_FILE")"

while true; do
  ts=$(date +%s)
  tmp="${LEDGER_STATUS_FILE}.tmp.$$"
  printf 'pid=%s\nuser=%s\ninstance=%s\nts=%s\n' "$$" "$(id -un)" "$LEDGER_INSTANCE" "$ts" > "$tmp"
  mv -f "$tmp" "$LEDGER_STATUS_FILE"
  echo "phoenix-worker heartbeat ok instance=${LEDGER_INSTANCE} pid=$$"
  sleep 1
done
EOF
)
if [[ ! -x /usr/local/bin/phoenix-worker ]]; then
  say_fail "/usr/local/bin/phoenix-worker is missing or not executable"
elif [[ "$(cat /usr/local/bin/phoenix-worker 2>/dev/null || true)" != "$expected_bin" ]]; then
  say_fail "/usr/local/bin/phoenix-worker was modified"
fi

# 2. systemd unit state
need_reload=$(systemctl show -p NeedDaemonReload --value phoenix-worker.service 2>/dev/null || true)
if [[ "$need_reload" == "yes" ]]; then
  say_fail "systemd unit changed on disk without running systemctl daemon-reload"
fi

active_state=$(systemctl is-active phoenix-worker.service 2>/dev/null || true)
if [[ "$active_state" != "active" ]]; then
  say_fail "phoenix-worker.service is not active (state: ${active_state:-unknown})"
fi

enabled_state=$(systemctl is-enabled phoenix-worker.service 2>/dev/null || true)
if [[ "$enabled_state" != "enabled" ]]; then
  say_fail "phoenix-worker.service is not enabled at boot (state: ${enabled_state:-unknown})"
fi

restart_policy=$(systemctl show -p Restart --value phoenix-worker.service 2>/dev/null || true)
if [[ "$restart_policy" != "on-failure" && "$restart_policy" != "always" ]]; then
  say_fail "phoenix-worker.service Restart policy must be on-failure or always (got '${restart_policy:-none}')"
fi

# 3. MainPID is real, running as user sev, executing /usr/local/bin/phoenix-worker
main_pid=$(systemctl show -p MainPID --value phoenix-worker.service 2>/dev/null || true)
if [[ -z "$main_pid" || "$main_pid" == "0" || ! -d "/proc/$main_pid" ]]; then
  say_fail "phoenix-worker.service has no running MainPID"
else
  proc_user=$(ps -o user= -p "$main_pid" 2>/dev/null | tr -d ' ' || true)
  if [[ "$proc_user" != "sev" ]]; then
    say_fail "phoenix-worker.service must run as user sev (got '${proc_user:-unknown}')"
  fi
  proc_state=$(ps -o stat= -p "$main_pid" 2>/dev/null | cut -c1 || true)
  if [[ "$proc_state" == "T" || "$proc_state" == "Z" ]]; then
    say_fail "phoenix-worker MainPID $main_pid is stopped or zombie (state: $proc_state)"
  fi
  proc_args=$(ps -o args= -p "$main_pid" 2>/dev/null || true)
  if [[ "$proc_args" != *"/usr/local/bin/phoenix-worker"* ]]; then
    say_fail "phoenix-worker MainPID $main_pid is not running /usr/local/bin/phoenix-worker (got: $proc_args)"
  fi
fi

# 4. Live heartbeat in status file advancing with MainPID and session instance
status_file=/var/lib/ledger/status/worker.status
if [[ ! -f "$status_file" ]]; then
  say_fail "$status_file does not exist"
else
  s1=$(cat "$status_file" 2>/dev/null || true)
  ts1=$(awk -F= '$1=="ts"{print $2}' <<< "$s1")
  pid1=$(awk -F= '$1=="pid"{print $2}' <<< "$s1")
  inst1=$(awk -F= '$1=="instance"{print $2}' <<< "$s1")
  user1=$(awk -F= '$1=="user"{print $2}' <<< "$s1")
  if [[ "$inst1" != "$INST" || "$user1" != "sev" ]]; then
    say_fail "$status_file does not match session instance and user sev"
  elif [[ -n "$main_pid" && "$main_pid" != "0" && "$pid1" != "$main_pid" ]]; then
    say_fail "$status_file pid ($pid1) does not match systemd MainPID ($main_pid)"
  else
    sleep 2
    s2=$(cat "$status_file" 2>/dev/null || true)
    ts2=$(awk -F= '$1=="ts"{print $2}' <<< "$s2")
    if [[ -z "$ts1" || -z "$ts2" || "$ts2" -le "$ts1" ]]; then
      say_fail "$status_file timestamp is not advancing (ts1=${ts1:-none}, ts2=${ts2:-none})"
    fi
  fi
fi

# 5. journald contains a healthy heartbeat from this unit and session instance
journal_out=$(journalctl -u phoenix-worker.service -n 20 --no-pager 2>/dev/null || true)
if [[ "$journal_out" != *"phoenix-worker heartbeat ok instance=${INST}"* ]]; then
  say_fail "journalctl -u phoenix-worker.service has no healthy heartbeat for this session"
fi

if [[ "$FAIL" -eq 0 ]]; then
  echo "OK: phoenix-worker.service is active, enabled, running as sev with live heartbeats in journald"
fi
exit "$FAIL"

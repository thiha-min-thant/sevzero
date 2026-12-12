#!/usr/bin/env bash
set -uo pipefail

FAIL=0
say_fail() {
  echo "FAIL: $*"
  FAIL=1
}

instance_of() {
  printf '%s:linux/scheduling/build-systemd-timer' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

# 1. Collateral integrity: audit script and env file must be untouched
expected_env=$(cat <<EOF
LEDGER_AUDIT_LOG=/var/lib/ledger/audit.log
LEDGER_INSTANCE=${INST}
EOF
)
if [[ ! -f /etc/ledger/audit.env ]]; then
  say_fail "/etc/ledger/audit.env is missing"
elif [[ "$(cat /etc/ledger/audit.env 2>/dev/null || true)" != "$expected_env" ]]; then
  say_fail "/etc/ledger/audit.env was modified"
fi

expected_bin=$(cat <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=/dev/null
source /etc/ledger/audit.env

ts=$(date +%s)
printf 'ts=%s instance=%s pid=%s\n' "$ts" "$LEDGER_INSTANCE" "$$" >> "$LEDGER_AUDIT_LOG"
echo "phoenix-audit ok instance=${LEDGER_INSTANCE} ts=${ts}"
EOF
)
if [[ ! -x /usr/local/bin/phoenix-audit ]]; then
  say_fail "/usr/local/bin/phoenix-audit is missing or not executable"
elif [[ "$(cat /usr/local/bin/phoenix-audit 2>/dev/null || true)" != "$expected_bin" ]]; then
  say_fail "/usr/local/bin/phoenix-audit was modified"
fi

# 2. systemd service unit configuration
svc_load=$(systemctl show -p LoadState --value phoenix-audit.service 2>/dev/null || true)
if [[ "$svc_load" != "loaded" ]]; then
  say_fail "phoenix-audit.service is not loaded (LoadState: ${svc_load:-missing})"
else
  svc_reload=$(systemctl show -p NeedDaemonReload --value phoenix-audit.service 2>/dev/null || true)
  if [[ "$svc_reload" == "yes" ]]; then
    say_fail "phoenix-audit.service changed on disk without running systemctl daemon-reload"
  fi
  svc_type=$(systemctl show -p Type --value phoenix-audit.service 2>/dev/null || true)
  if [[ "$svc_type" != "oneshot" ]]; then
    say_fail "phoenix-audit.service Type must be oneshot (got '${svc_type:-none}')"
  fi
  svc_exec=$(systemctl show -p ExecStart --value phoenix-audit.service 2>/dev/null || true)
  if [[ "$svc_exec" != *"path=/usr/local/bin/phoenix-audit"* ]]; then
    say_fail "phoenix-audit.service ExecStart must invoke /usr/local/bin/phoenix-audit (got '${svc_exec:-none}')"
  fi
fi

# 3. systemd timer unit configuration and state
tmr_load=$(systemctl show -p LoadState --value phoenix-audit.timer 2>/dev/null || true)
if [[ "$tmr_load" != "loaded" ]]; then
  say_fail "phoenix-audit.timer is not loaded (LoadState: ${tmr_load:-missing})"
else
  tmr_reload=$(systemctl show -p NeedDaemonReload --value phoenix-audit.timer 2>/dev/null || true)
  if [[ "$tmr_reload" == "yes" ]]; then
    say_fail "phoenix-audit.timer changed on disk without running systemctl daemon-reload"
  fi
  tmr_active=$(systemctl is-active phoenix-audit.timer 2>/dev/null || true)
  if [[ "$tmr_active" != "active" ]]; then
    say_fail "phoenix-audit.timer is not active (state: ${tmr_active:-unknown})"
  fi
  tmr_enabled=$(systemctl is-enabled phoenix-audit.timer 2>/dev/null || true)
  if [[ "$tmr_enabled" != "enabled" ]]; then
    say_fail "phoenix-audit.timer is not enabled at boot (state: ${tmr_enabled:-unknown})"
  fi
  tmr_unit=$(systemctl show -p Unit --value phoenix-audit.timer 2>/dev/null || true)
  if [[ "$tmr_unit" != "phoenix-audit.service" ]]; then
    say_fail "phoenix-audit.timer must trigger phoenix-audit.service (got '${tmr_unit:-none}')"
  fi
  tmr_monotonic=$(systemctl show -p TimersMonotonic --value phoenix-audit.timer 2>/dev/null || true)
  if [[ "$tmr_monotonic" != *"OnBootUSec=5s"* ]]; then
    say_fail "phoenix-audit.timer must set OnBootSec=5s (got '${tmr_monotonic:-none}')"
  fi
  if [[ "$tmr_monotonic" != *"OnUnitActiveUSec=5s"* ]]; then
    say_fail "phoenix-audit.timer must set OnUnitActiveSec=5s (got '${tmr_monotonic:-none}')"
  fi
  tmr_acc=$(systemctl show -p AccuracyUSec --value phoenix-audit.timer 2>/dev/null || true)
  if [[ "$tmr_acc" != "1s" ]]; then
    say_fail "phoenix-audit.timer must set AccuracySec=1s (got '${tmr_acc:-none}')"
  fi
fi

# 4. Timer actually fires and advances entries in /var/lib/ledger/audit.log
audit_log=/var/lib/ledger/audit.log
trig1=$(systemctl show -p LastTriggerUSecMonotonic --value phoenix-audit.timer 2>/dev/null || true)
count1=0
if [[ -f "$audit_log" ]]; then
  count1=$(grep -c "instance=${INST} " "$audit_log" 2>/dev/null || true)
fi

sleep 7

trig2=$(systemctl show -p LastTriggerUSecMonotonic --value phoenix-audit.timer 2>/dev/null || true)
count2=0
if [[ -f "$audit_log" ]]; then
  count2=$(grep -c "instance=${INST} " "$audit_log" 2>/dev/null || true)
fi

if [[ ! -f "$audit_log" ]]; then
  say_fail "$audit_log does not exist"
elif [[ "$count2" -le "$count1" || "$count2" -lt 1 ]]; then
  say_fail "$audit_log entries for this session did not advance over 7s (count1=${count1}, count2=${count2})"
fi

if [[ -z "$trig2" || "$trig2" == "0" || "$trig2" == "$trig1" ]]; then
  say_fail "phoenix-audit.timer did not trigger during the 7s check window (trig1=${trig1:-0}, trig2=${trig2:-0})"
fi

# 5. journald contains an invocation from phoenix-audit.service for this session
journal_out=$(journalctl -u phoenix-audit.service -n 20 --no-pager 2>/dev/null || true)
if [[ "$journal_out" != *"phoenix-audit ok instance=${INST}"* ]]; then
  say_fail "journalctl -u phoenix-audit.service has no healthy run for this session"
fi

if [[ "$FAIL" -eq 0 ]]; then
  echo "OK: phoenix-audit.timer is active and enabled, firing phoenix-audit.service every 5s into /var/lib/ledger/audit.log"
fi
exit "$FAIL"

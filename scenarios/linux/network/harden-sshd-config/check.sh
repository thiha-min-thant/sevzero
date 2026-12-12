#!/usr/bin/env bash
set -uo pipefail

FAIL=0
say_fail() {
  echo "FAIL: $*"
  FAIL=1
}

DROPIN=/etc/ssh/sshd_config.d/99-ledger.conf

# 1. Drop-in file exists with required directives
if [[ ! -f "$DROPIN" ]]; then
  say_fail "$DROPIN does not exist"
else
  has_directive() {
    local key=$1 val=$2
    awk -v k="${key,,}" -v v="${val,,}" '
      /^[[:space:]]*(#|$)/ { next }
      {
        if (tolower($1) == k && tolower($2) == v && NF == 2) { found=1 }
      }
      END { exit(found ? 0 : 1) }
    ' "$DROPIN"
  }

  if ! has_directive PermitRootLogin no; then
    say_fail "$DROPIN must set 'PermitRootLogin no'"
  fi
  if ! has_directive PasswordAuthentication no; then
    say_fail "$DROPIN must set 'PasswordAuthentication no'"
  fi
  if ! has_directive MaxAuthTries 3; then
    say_fail "$DROPIN must set 'MaxAuthTries 3'"
  fi
fi

# 2. Full sshd configuration validates cleanly
if ! sshd -t >/dev/null 2>&1; then
  say_fail "sshd -t failed; fix syntax errors in sshd configuration"
fi

# 3. Effective sshd configuration matches required hardening and preserves PubkeyAuthentication
eff=$(sshd -T 2>/dev/null || true)
check_eff() {
  local line=$1 label=$2
  if ! grep -Fx "$line" <<< "$eff" >/dev/null 2>&1; then
    actual=$(awk -v k="${line%% *}" '$1==k {print $2; exit}' <<< "$eff")
    say_fail "effective sshd setting for ${label} is '${actual:-unknown}' (expected '${line#* }')"
  fi
}

check_eff "permitrootlogin no" "PermitRootLogin"
check_eff "passwordauthentication no" "PasswordAuthentication"
check_eff "maxauthtries 3" "MaxAuthTries"
check_eff "pubkeyauthentication yes" "PubkeyAuthentication"

# 4. ssh.service is active and was reloaded/restarted after 99-ledger.conf was written
ssh_state=$(systemctl is-active ssh.service 2>/dev/null || true)
if [[ "$ssh_state" != "active" ]]; then
  say_fail "ssh.service is not active (state: ${ssh_state:-unknown})"
elif [[ -f "$DROPIN" ]]; then
  dropin_mtime=$(stat -c %Y "$DROPIN" 2>/dev/null || echo 0)
  svc_ts_str=$(systemctl show -p StateChangeTimestamp --value ssh.service 2>/dev/null || true)
  svc_ts=$(date -d "$svc_ts_str" +%s 2>/dev/null || echo 0)
  if [[ "$svc_ts" -lt "$dropin_mtime" ]]; then
    say_fail "ssh.service has not been reloaded since $DROPIN was modified (run systemctl reload ssh.service)"
  fi
fi

if [[ "$FAIL" -eq 0 ]]; then
  echo "OK: /etc/ssh/sshd_config.d/99-ledger.conf validated with sshd -t and applied cleanly to ssh.service"
fi
exit "$FAIL"

#!/usr/bin/env bash
set -uo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

FAIL=0
say_fail() {
  echo "FAIL: $*"
  FAIL=1
}

instance_of() {
  printf '%s:linux/files/fix-broken-symlinks' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)
V20=/etc/ledger/releases/v2.0
ACTIVE=/etc/ledger/active

# 1. Collateral: release files under /etc/ledger/releases/v2.0/ must be regular files and untouched
check_release_file() {
  local name=$1 expected=$2
  local path="${V20}/${name}"
  if [[ -L "$path" || ! -f "$path" ]]; then
    say_fail "$path is missing or not a regular file; leave release files intact"
    return
  fi
  if [[ "$(cat "$path" 2>/dev/null || true)" != "$expected" ]]; then
    say_fail "$path was modified; leave release files intact"
  fi
}

check_release_file api.conf "$(cat <<EOF
SERVICE=phoenix-api
RELEASE=v2.0
PORT=8080
INSTANCE=${INST}
EOF
)"

check_release_file worker.conf "$(cat <<EOF
SERVICE=phoenix-worker
RELEASE=v2.0
CONCURRENCY=4
INSTANCE=${INST}
EOF
)"

check_release_file logging.conf "$(cat <<EOF
LOG_LEVEL=info
RELEASE=v2.0
FORMAT=json
INSTANCE=${INST}
EOF
)"

# 2. Reject shortcut of recreating retired /etc/ledger/releases/v1.9
if [[ -e /etc/ledger/releases/v1.9 || -L /etc/ledger/releases/v1.9 ]]; then
  say_fail "/etc/ledger/releases/v1.9 should not be recreated; repoint symlinks to $V20 instead"
fi

# 3. Verify all three links in /etc/ledger/active/ are valid symlinks resolving to v2.0
for name in api.conf worker.conf logging.conf; do
  link="${ACTIVE}/${name}"
  want="${V20}/${name}"
  if [[ ! -L "$link" ]]; then
    say_fail "$link is not a symbolic link (do not replace symlinks with file copies)"
  elif [[ ! -e "$link" ]]; then
    say_fail "$link is a dangling symbolic link"
  else
    resolved=$(readlink -f "$link" 2>/dev/null || true)
    if [[ "$resolved" != "$want" ]]; then
      say_fail "$link resolves to '${resolved:-<broken>}' (expected '$want')"
    fi
  fi
done

# 4. No remaining broken symlinks under /etc/ledger/active
broken=$(find "$ACTIVE" -xtype l 2>/dev/null || true)
if [[ -n "$broken" ]]; then
  say_fail "dangling symlinks remain under $ACTIVE: $broken"
fi

if [[ "$FAIL" -eq 0 ]]; then
  echo "OK: all symlinks in /etc/ledger/active/ resolve cleanly to /etc/ledger/releases/v2.0/ with release files intact"
fi
exit "$FAIL"

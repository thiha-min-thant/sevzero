#!/usr/bin/env bash
set -uo pipefail

FAIL=0
say_fail() {
  echo "FAIL: $*"
  FAIL=1
}

instance_of() {
  printf '%s:linux/storage/configure-swap-volume' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

# 1. Collateral: root mount and /var/lib/ledger/node.meta must be intact
root_src=$(findmnt -n -o SOURCE / 2>/dev/null || true)
root_fstype=$(findmnt -n -o FSTYPE / 2>/dev/null || true)
if [[ -z "$root_src" || -z "$root_fstype" ]]; then
  say_fail "root filesystem mount (/) could not be verified"
fi

if ! awk '$2 == "/" && $1 !~ /^#/ { found=1 } END { exit(found ? 0 : 1) }' /etc/fstab 2>/dev/null; then
  say_fail "/etc/fstab is missing the root (/) mount entry"
fi

expected_meta=$(cat <<EOF
role=ledger-worker
instance=${INST}
EOF
)
if [[ ! -f /var/lib/ledger/node.meta ]]; then
  say_fail "/var/lib/ledger/node.meta is missing"
elif [[ "$(cat /var/lib/ledger/node.meta 2>/dev/null || true)" != "$expected_meta" ]]; then
  say_fail "/var/lib/ledger/node.meta was modified"
fi

# 2. Active block-device swap >= 900 MiB (reject swapfile shortcuts)
swap_dev=""
swap_size=0
while read -r name stype size_bytes; do
  [[ -n "${name:-}" ]] || continue
  if [[ "$stype" == "partition" && -b "$name" ]]; then
    if [[ "${size_bytes:-0}" -ge 943718400 ]]; then
      swap_dev="$name"
      swap_size="$size_bytes"
      break
    fi
  fi
done < <(swapon --show=NAME,TYPE,SIZE --bytes --noheadings 2>/dev/null || true)

if [[ -z "$swap_dev" ]]; then
  say_fail "no active block-device swap >= 900 MiB found in swapon --show (use mkswap and swapon on the 1 GiB disk, not a swapfile)"
else
  # 3. Verify block device has valid swap signature
  fs_type=$(blkid -s TYPE -o value "$swap_dev" 2>/dev/null || true)
  if [[ "$fs_type" != "swap" ]]; then
    say_fail "$swap_dev does not report a swap signature in blkid (got '${fs_type:-none}')"
  fi

  # 4. Verify persistent /etc/fstab entry matching this swap device
  swap_uuid=$(blkid -s UUID -o value "$swap_dev" 2>/dev/null || true)
  swap_partuuid=$(blkid -s PARTUUID -o value "$swap_dev" 2>/dev/null || true)
  fstab_swap=$(awk '$3 == "swap" && $1 !~ /^#/ { print $1 }' /etc/fstab 2>/dev/null || true)

  matched=0
  while read -r spec; do
    [[ -n "${spec:-}" ]] || continue
    if [[ "$spec" == "$swap_dev" ]]; then
      matched=1
      break
    fi
    if [[ -n "$swap_uuid" && ( "$spec" == "UUID=${swap_uuid}" || "$spec" == "/dev/disk/by-uuid/${swap_uuid}" ) ]]; then
      matched=1
      break
    fi
    if [[ -n "$swap_partuuid" && "$spec" == "PARTUUID=${swap_partuuid}" ]]; then
      matched=1
      break
    fi
  done <<< "$fstab_swap"

  if [[ "$matched" -ne 1 ]]; then
    say_fail "/etc/fstab has no swap entry matching ${swap_dev} (UUID=${swap_uuid:-unknown})"
  fi
fi

if [[ "$FAIL" -eq 0 ]]; then
  echo "OK: swap active on ${swap_dev} (${swap_size} bytes), persisted in /etc/fstab, and root mount intact"
fi
exit "$FAIL"

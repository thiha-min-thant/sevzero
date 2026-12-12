#!/usr/bin/env bash
set -uo pipefail

FAIL=0
say_fail() {
  echo "FAIL: $*"
  FAIL=1
}

instance_of() {
  printf '%s:linux/storage/extend-lvm-volume' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

# 1. Volume group vg_ledger must have at least 2 physical volumes
pv_count=$(vgs --noheadings -o pv_count vg_ledger 2>/dev/null | tr -d ' ' || true)
if [[ -z "$pv_count" ]]; then
  say_fail "volume group vg_ledger does not exist"
elif [[ "$pv_count" -lt 2 ]]; then
  say_fail "volume group vg_ledger must include the new 2GiB physical volume (pv_count=${pv_count}, want >= 2)"
fi

# 2. Logical volume /dev/vg_ledger/lv_archive must be >= 2000 MiB (2097152000 bytes)
lv_bytes=$(lvs --noheadings --units b --nosuffix -o lv_size /dev/vg_ledger/lv_archive 2>/dev/null | tr -d ' ' || true)
if [[ -z "$lv_bytes" ]]; then
  say_fail "logical volume /dev/vg_ledger/lv_archive does not exist"
elif [[ "$lv_bytes" -lt 2097152000 ]]; then
  say_fail "logical volume /dev/vg_ledger/lv_archive is too small (${lv_bytes} bytes, want >= 2097152000)"
fi

# 3. /srv/ledger/archive must be mounted on /dev/mapper/vg_ledger-lv_archive as ext4
mount_src=$(findmnt -n -o SOURCE /srv/ledger/archive 2>/dev/null || true)
mount_fstype=$(findmnt -n -o FSTYPE /srv/ledger/archive 2>/dev/null || true)
if [[ -z "$mount_src" ]]; then
  say_fail "/srv/ledger/archive is not mounted"
else
  if [[ "$mount_fstype" != "ext4" ]]; then
    say_fail "/srv/ledger/archive filesystem type must be ext4 (got '${mount_fstype}')"
  fi
  if [[ "$mount_src" != "/dev/mapper/vg_ledger-lv_archive" && "$mount_src" != "/dev/vg_ledger/lv_archive" ]]; then
    say_fail "/srv/ledger/archive must be backed by /dev/mapper/vg_ledger-lv_archive (got '${mount_src}')"
  fi
fi

# 4. Resized ext4 filesystem capacity must be >= 1.9 GiB (1992294 KiB)
fs_kib=$(df -Pk /srv/ledger/archive 2>/dev/null | awk 'NR==2 {print $2}' || true)
if [[ -z "$fs_kib" || "$fs_kib" -lt 1992294 ]]; then
  say_fail "/srv/ledger/archive ext4 filesystem was not grown (total=${fs_kib:-0} KiB, want >= 1992294 KiB; run resize2fs)"
fi

# 5. /etc/fstab entry preserved and matches current UUID
if [[ -e /dev/vg_ledger/lv_archive ]]; then
  lv_uuid=$(blkid -s UUID -o value /dev/vg_ledger/lv_archive 2>/dev/null || true)
  fstab_line=$(awk '$2=="/srv/ledger/archive" && $1 !~ /^#/ {print $0}' /etc/fstab 2>/dev/null || true)
  if [[ -z "$fstab_line" ]]; then
    say_fail "/etc/fstab is missing the /srv/ledger/archive mount entry"
  elif [[ -n "$lv_uuid" && "$fstab_line" != *"$lv_uuid"* && "$fstab_line" != *"/dev/vg_ledger/lv_archive"* && "$fstab_line" != *"/dev/mapper/vg_ledger-lv_archive"* ]]; then
    say_fail "/etc/fstab entry for /srv/ledger/archive does not match lv_archive UUID or device"
  fi
fi

# 6. Existing ledger.seq data must survive intact (no mkfs wipe!)
expected_seq=$(cat <<EOF
ledger_archive=v1
instance=${INST}
seq=420918
EOF
)
if [[ ! -f /srv/ledger/archive/ledger.seq ]]; then
  say_fail "/srv/ledger/archive/ledger.seq is missing (data was lost)"
elif [[ "$(cat /srv/ledger/archive/ledger.seq 2>/dev/null || true)" != "$expected_seq" ]]; then
  say_fail "/srv/ledger/archive/ledger.seq content was altered or corrupted"
fi

if [[ "$FAIL" -eq 0 ]]; then
  echo "OK: vg_ledger extended with 2GiB PV, lv_archive and ext4 filesystem grown >= 2GiB with ledger.seq intact"
fi
exit "$FAIL"

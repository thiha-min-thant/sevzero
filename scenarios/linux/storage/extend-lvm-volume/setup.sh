#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

instance_of() {
  printf '%s:linux/storage/extend-lvm-volume' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

if ! command -v pvcreate >/dev/null 2>&1; then
  apt-get update -qq >/dev/null
  apt-get install -y -qq --no-install-recommends lvm2 e2fsprogs >/dev/null
fi

# Discover the two extra unmounted raw disks attached by Lima (1 GiB and 2 GiB).
disk_1g=""
disk_2g=""
while read -r name size_bytes dtype mountpoint; do
  if [[ "$dtype" != "disk" || -n "${mountpoint:-}" ]]; then
    continue
  fi
  dev="/dev/${name}"
  # Skip disks that already have partitions or children.
  children=$(lsblk -ln -o NAME "$dev" | wc -l)
  if [[ "$children" -gt 1 ]]; then
    continue
  fi
  # ~1 GiB (900 MiB .. 1.5 GiB)
  if [[ "$size_bytes" -ge 943718400 && "$size_bytes" -le 1610612736 && -z "$disk_1g" ]]; then
    disk_1g="$dev"
  # ~2 GiB (1.8 GiB .. 2.5 GiB)
  elif [[ "$size_bytes" -ge 1932735283 && "$size_bytes" -le 2684354560 && -z "$disk_2g" ]]; then
    disk_2g="$dev"
  fi
done < <(lsblk -b -dn -o NAME,SIZE,TYPE,MOUNTPOINT)

if [[ -z "$disk_1g" || -z "$disk_2g" ]]; then
  echo "expected one 1GiB and one 2GiB unused disk; lsblk output:" >&2
  lsblk -o NAME,SIZE,TYPE,MOUNTPOINT >&2
  exit 1
fi

pvcreate -ff -y "$disk_1g" >/dev/null
vgcreate vg_ledger "$disk_1g" >/dev/null
lvcreate -y -L 512M -n lv_archive vg_ledger >/dev/null
mkfs.ext4 -q /dev/vg_ledger/lv_archive

mkdir -p /srv/ledger/archive
mount /dev/vg_ledger/lv_archive /srv/ledger/archive

uuid=$(blkid -s UUID -o value /dev/vg_ledger/lv_archive)
if ! grep -F "/srv/ledger/archive" /etc/fstab >/dev/null 2>&1; then
  printf 'UUID=%s /srv/ledger/archive ext4 defaults 0 2\n' "$uuid" >> /etc/fstab
fi

cat > /srv/ledger/archive/ledger.seq <<EOF
ledger_archive=v1
instance=${INST}
seq=420918
EOF
chmod 0644 /srv/ledger/archive/ledger.seq

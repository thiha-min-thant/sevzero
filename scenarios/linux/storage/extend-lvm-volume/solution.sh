#!/usr/bin/env bash
set -euo pipefail

# Find the unused 2 GiB block device
new_disk=""
while read -r name size_bytes dtype mountpoint; do
  if [[ "$dtype" != "disk" || -n "${mountpoint:-}" ]]; then
    continue
  fi
  dev="/dev/${name}"
  if pvs --noheadings -o pv_name "$dev" >/dev/null 2>&1; then
    continue
  fi
  children=$(lsblk -ln -o NAME "$dev" | wc -l)
  if [[ "$children" -gt 1 ]]; then
    continue
  fi
  if [[ "$size_bytes" -ge 1932735283 && "$size_bytes" -le 2684354560 ]]; then
    new_disk="$dev"
    break
  fi
done < <(lsblk -b -dn -o NAME,SIZE,TYPE,MOUNTPOINT)

if [[ -z "$new_disk" ]]; then
  echo "could not find unused 2GiB disk" >&2
  lsblk -o NAME,SIZE,TYPE,MOUNTPOINT >&2
  exit 1
fi

pvcreate "$new_disk" >/dev/null
vgextend vg_ledger "$new_disk" >/dev/null
lvextend -r -L 2G /dev/vg_ledger/lv_archive >/dev/null

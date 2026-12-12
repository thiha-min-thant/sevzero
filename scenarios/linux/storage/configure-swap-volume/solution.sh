#!/usr/bin/env bash
set -euo pipefail

swap_disk=""
while read -r name size_bytes dtype mountpoint; do
  if [[ "$dtype" != "disk" || -n "${mountpoint:-}" ]]; then
    continue
  fi
  dev="/dev/${name}"
  children=$(lsblk -ln -o NAME "$dev" | wc -l)
  if [[ "$children" -gt 1 ]]; then
    continue
  fi
  if [[ "$size_bytes" -ge 943718400 && "$size_bytes" -le 1610612736 ]]; then
    swap_disk="$dev"
    break
  fi
done < <(lsblk -b -dn -o NAME,SIZE,TYPE,MOUNTPOINT)

if [[ -z "$swap_disk" ]]; then
  echo "solution: could not find unused 1GiB disk" >&2
  lsblk -o NAME,SIZE,TYPE,MOUNTPOINT >&2
  exit 1
fi

mkswap "$swap_disk" >/dev/null
swapon "$swap_disk"

uuid=$(blkid -s UUID -o value "$swap_disk")
printf 'UUID=%s none swap sw 0 0\n' "$uuid" >> /etc/fstab

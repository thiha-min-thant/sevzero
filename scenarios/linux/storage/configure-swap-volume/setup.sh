#!/usr/bin/env bash
set -euo pipefail

instance_of() {
  printf '%s:linux/storage/configure-swap-volume' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

mkdir -p /var/lib/ledger
cat > /var/lib/ledger/node.meta <<EOF
role=ledger-worker
instance=${INST}
EOF
chmod 0644 /var/lib/ledger/node.meta

# Verify the 1 GiB extra raw disk is attached and unused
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
  echo "setup: expected an unused 1GiB disk; lsblk output:" >&2
  lsblk -o NAME,SIZE,TYPE,MOUNTPOINT >&2
  exit 1
fi

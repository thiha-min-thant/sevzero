#!/usr/bin/env bash
set -euo pipefail

mkdir -p /etc/ssh/sshd_config.d
rm -f /etc/ssh/sshd_config.d/99-ledger.conf

if ! systemctl is-active --quiet ssh.service; then
  systemctl start ssh.service
fi

if ! sshd -t; then
  echo "setup: baseline sshd -t failed" >&2
  exit 1
fi

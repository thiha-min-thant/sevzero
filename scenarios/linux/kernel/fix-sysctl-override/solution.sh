#!/usr/bin/env bash
set -euo pipefail

rm -f /etc/sysctl.d/99-override.conf
sysctl --system >/dev/null 2>&1

if [[ "$(sysctl -n net.ipv4.ip_forward 2>/dev/null || true)" != "1" ]]; then
  echo "solution: net.ipv4.ip_forward is still not 1 after reload" >&2
  exit 1
fi

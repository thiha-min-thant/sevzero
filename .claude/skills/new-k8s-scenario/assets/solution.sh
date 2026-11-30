#!/usr/bin/env bash
# Reference fix for __ID__: the fix a reviewer would sign off on. Used only
# by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=__NS__

# TODO: the fix (kubectl patch/delete/apply with explicit --timeout).

for _ in $(seq 1 30); do
  if kubectl -n "$NS" logs deploy/__APP__-client --tail=1 2>/dev/null | grep 'ok: __APP__ answered' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: the client did not recover" >&2
exit 1

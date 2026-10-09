#!/usr/bin/env bash
# Brings the host up as QA left it after their expiry test: the signer's
# environment file still carries the time-travel kit's settings, the issuer
# mints tokens on the real clock, and the signer runs under its supervisor
# the way it is deployed. Waits for the symptom the brief describes: every
# token rejected as not yet valid.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
ENV_FILE=/etc/ledger/signer.env
KEY=/etc/ledger/signing.key
STATUS=/var/lib/ledger/status/signer.status

# The kit's library lives under the architecture's multiarch directory.
shopt -s nullglob
libs=(/usr/lib/*/faketime/libfaketime.so.1)
shopt -u nullglob
if [ "${#libs[@]}" -eq 0 ]; then
  echo "setup: libfaketime.so.1 not found under /usr/lib/*/faketime" >&2
  exit 1
fi

umask 077
od -An -tx1 -N 32 /dev/urandom | tr -d ' \n' > "$KEY"
echo >> "$KEY"
umask 022
cat > "$ENV_FILE" <<ENV
# phoenix-signer runtime environment, sourced by signer-run
LEDGER_SIGNING_KEY=$KEY
LEDGER_TOKEN_FILE=/var/lib/ledger/tokens/current.token
# QA-2291 expiry test: run the signer three days in the past (remove after the test)
LD_PRELOAD=${libs[0]}
FAKETIME=-3d
DONT_FAKE_MONOTONIC=1
ENV
chmod 0644 "$ENV_FILE"

LEDGER_INSTANCE="$SEV_NONCE" setsid /usr/local/lib/ledger/phoenix-issuer </dev/null >/dev/null 2>&1 &
LEDGER_INSTANCE="$SEV_NONCE" setsid /usr/local/lib/ledger/signer-supervise </dev/null >/dev/null 2>&1 &

# The broken state is the verdict, not the preloaded library.
for _ in $(seq 1 60); do
  if grep -qs '^reject reason=not-yet-valid ' "$STATUS"; then
    exit 0
  fi
  sleep 0.5
done
echo "setup: phoenix-signer never reported a not-yet-valid token within 30s" >&2
{ cat "$STATUS"; tail -n 5 /var/log/ledger/signer.log; ps -eo pid,ppid,stat,args --forest; } 2>/dev/null >&2 || true
exit 1

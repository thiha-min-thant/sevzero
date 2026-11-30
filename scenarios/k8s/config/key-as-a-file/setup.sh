#!/usr/bin/env bash
# Prepares the starting state for k8s/config/key-as-a-file: phoenix-signer
# without its key, and a Secret that holds it next to a key it must not get.
# Nothing is broken; the trainee mounts the one key. Runs on the host with
# kubectl only, written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
DEADLINE=$(( $(date +%s) + 270 ))
budget() {
  local want=$1 left
  left=$(( DEADLINE - $(date +%s) ))
  if [ "$left" -lt 1 ]; then left=1; fi
  if [ "$left" -lt "$want" ]; then echo "$left"; else echo "$want"; fi
}
k() { kubectl --request-timeout=60s "$@"; }
mark() { echo "setup: +$SECONDS""s $*"; }
die() {
  echo "setup: $*" >&2
  kubectl --request-timeout=10s -n "$NS" get all >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}
# wait_log DEPLOY PATTERN TRIES: true once one of the client's last two log
# lines matches, checked every 3 s and never past the deadline.
wait_log() {
  local deploy=$1 pattern=$2 tries=$3 i=0
  while [ "$i" -lt "$tries" ]; do
    if [ "$(date +%s)" -ge "$DEADLINE" ]; then return 1; fi
    if k -n "$NS" logs "deploy/$deploy" --tail=2 2>/dev/null | grep -E "$pattern" >/dev/null; then return 0; fi
    sleep 3
    i=$(( i + 1 ))
  done
  return 1
}
# sha256_of TEXT: the hex digest, with whichever tool the host has.
sha256_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | sha256sum)
  else
    digest=$(printf '%s' "$1" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
# Both keys are derived from the session nonce: check.sh recomputes the
# signing key's fingerprint and compares it with the one the container logs,
# so no other content in that file passes.
signing=$(sha256_of "$SEV_NONCE:signing")
staging=$(sha256_of "$SEV_NONCE:staging")
k -n "$NS" create secret generic phoenix-signing \
  --from-literal=signing.key="$signing" --from-literal=staging.key="$staging" >/dev/null \
  || die "could not create the Secret"
k apply -f manifests/10-phoenix-signer.yaml >/dev/null || die "could not apply phoenix-signer"
# The nonce tells check.sh that the Deployment is the deployed object and not
# a recreated one. It is the trainee's to edit, so only identity is graded.
k -n "$NS" annotate deploy phoenix-signer "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag phoenix-signer"
kubectl -n "$NS" rollout status deploy/phoenix-signer --timeout="$(budget 150)s" >/dev/null || die "phoenix-signer did not roll out"
wait_log phoenix-signer 'no signing key at' 30 || die "phoenix-signer never reported the missing key"
mark "phoenix-signer has no key; the Secret holds two"

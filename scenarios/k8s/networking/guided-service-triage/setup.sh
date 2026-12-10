#!/usr/bin/env bash
# Sets up k8s/networking/guided-service-triage: deploys phoenix-reporter,
# a phoenix-reporter Service with a mismatched tier selector (zero endpoints),
# and caller phoenix-gateway. Waits for the unreachable symptom.
# Runs on the host with kubectl only, written for bash 3.2.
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
  kubectl --request-timeout=10s -n "$NS" get all,endpoints >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}
hash_uid() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$1" "$SEV_NONCE" | sha256sum)
  else
    digest=$(printf '%s:%s' "$1" "$SEV_NONCE" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace"
k apply -f manifests/10-phoenix-reporter.yaml >/dev/null || die "could not apply phoenix-reporter"
k apply -f manifests/20-phoenix-reporter-svc.yaml >/dev/null || die "could not apply phoenix-reporter Service"
k apply -f manifests/30-phoenix-gateway.yaml >/dev/null || die "could not apply phoenix-gateway"

svc_uid=$(k -n "$NS" get svc phoenix-reporter -o jsonpath='{.metadata.uid}') \
  || die "could not read phoenix-reporter Service uid"
[ -n "$svc_uid" ] || die "phoenix-reporter Service uid is empty"
rep_uid=$(k -n "$NS" get deploy phoenix-reporter -o jsonpath='{.metadata.uid}') \
  || die "could not read phoenix-reporter Deployment uid"
[ -n "$rep_uid" ] || die "phoenix-reporter Deployment uid is empty"
gw_uid=$(k -n "$NS" get deploy phoenix-gateway -o jsonpath='{.metadata.uid}') \
  || die "could not read phoenix-gateway Deployment uid"
[ -n "$gw_uid" ] || die "phoenix-gateway Deployment uid is empty"

svc_uid_hash=$(hash_uid "$svc_uid")
rep_uid_hash=$(hash_uid "$rep_uid")
gw_uid_hash=$(hash_uid "$gw_uid")
k annotate namespace "$NS" \
  "ledger.internal/svc-uid-hash=$svc_uid_hash" \
  "ledger.internal/reporter-uid-hash=$rep_uid_hash" \
  "ledger.internal/gateway-uid-hash=$gw_uid_hash" \
  --overwrite >/dev/null \
  || die "could not annotate namespace with object uid hashes"

kubectl -n "$NS" rollout status deploy/phoenix-reporter --timeout="$(budget 150)s" >/dev/null \
  || die "phoenix-reporter did not roll out"
kubectl -n "$NS" rollout status deploy/phoenix-gateway --timeout="$(budget 150)s" >/dev/null \
  || die "phoenix-gateway did not roll out"

# Wait for the symptom: zero endpoints and phoenix-gateway logging unreachable.
while [ "$(date +%s)" -lt "$DEADLINE" ]; do
  ep_ips=$(k -n "$NS" get endpoints phoenix-reporter -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null || true)
  if [ -z "$ep_ips" ] \
    && k -n "$NS" logs deploy/phoenix-gateway --tail=5 2>/dev/null | grep 'phoenix-reporter unreachable' >/dev/null; then
    mark "phoenix-reporter has zero endpoints and phoenix-gateway logs unreachable"
    exit 0
  fi
  sleep 2
done

die "symptom never appeared (phoenix-gateway did not log unreachable)"

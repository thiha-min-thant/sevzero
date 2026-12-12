#!/usr/bin/env bash
# Sets up k8s/security/fix-restricted-pod: creates namespace ledger enforcing
# the restricted Pod Security Standard, deploys phoenix-api without a
# restricted securityContext (so its ReplicaSet fails pod creation), deploys
# Service phoenix-api and compliant caller phoenix-web. Waits for the
# ReplicaFailure PodSecurity rejection and unreachable logs.
# Host script: bash 3.2, kubectl only.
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
hash_uid() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$1" "$SEV_NONCE" | sha256sum)
  else
    digest=$(printf '%s:%s' "$1" "$SEV_NONCE" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}

kubectl wait --for=condition=Ready nodes --all --timeout="$(budget 60)s" >/dev/null \
  || die "node did not become Ready"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/10-phoenix-api.yaml >/dev/null || die "could not apply phoenix-api"
k apply -f manifests/15-phoenix-api-svc.yaml >/dev/null || die "could not apply phoenix-api Service"
k apply -f manifests/20-phoenix-web.yaml >/dev/null || die "could not apply phoenix-web"

api_uid=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.uid}') || die "could not read phoenix-api uid"
svc_uid=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.uid}') || die "could not read phoenix-api Service uid"
web_uid=$(k -n "$NS" get deploy phoenix-web -o jsonpath='{.metadata.uid}') || die "could not read phoenix-web uid"
for v in "$api_uid" "$svc_uid" "$web_uid"; do
  [ -n "$v" ] || die "an object uid was empty"
done

k annotate namespace "$NS" \
  "ledger.internal/api-uid-hash=$(hash_uid "$api_uid")" \
  "ledger.internal/svc-uid-hash=$(hash_uid "$svc_uid")" \
  "ledger.internal/web-uid-hash=$(hash_uid "$web_uid")" \
  --overwrite >/dev/null || die "could not record uid hashes on namespace $NS"

kubectl -n "$NS" rollout status deploy/phoenix-web --timeout="$(budget 150)s" >/dev/null \
  || die "phoenix-web did not roll out"

while [ "$(date +%s)" -lt "$DEADLINE" ]; do
  rs_msg=$(k -n "$NS" get rs -l app=phoenix-api -o jsonpath='{.items[0].status.conditions[?(@.type=="ReplicaFailure")].message}' 2>/dev/null || true)
  if printf '%s\n' "$rs_msg" | grep 'PodSecurity' >/dev/null \
    && k -n "$NS" logs deploy/phoenix-web --tail=3 2>/dev/null | grep 'api=unreachable' >/dev/null; then
    mark "phoenix-api ReplicaSet blocked by restricted PodSecurity and phoenix-web logs unreachable"
    exit 0
  fi
  sleep 3
done

die "symptom never appeared (phoenix-api ReplicaSet did not report PodSecurity rejection)"

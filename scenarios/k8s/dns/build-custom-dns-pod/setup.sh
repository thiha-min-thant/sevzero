#!/usr/bin/env bash
# Prepares the starting state for k8s/dns/build-custom-dns-pod: deploys
# phoenix-api and its ClusterIP Service in namespace ledger, waits for
# CoreDNS and phoenix-api to be Ready, and records salted UID hashes on the
# namespace. Runs on the host with kubectl only, written for bash 3.2.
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

kubectl -n kube-system rollout status deploy/coredns --timeout="$(budget 90)s" >/dev/null \
  || die "CoreDNS did not become Ready"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/10-phoenix-api.yaml >/dev/null || die "could not apply phoenix-api"

kubectl -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget 120)s" >/dev/null \
  || die "phoenix-api did not roll out"

api_deploy_uid=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.uid}') \
  || die "could not read phoenix-api Deployment uid"
api_svc_uid=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.uid}') \
  || die "could not read phoenix-api Service uid"
[ -n "$api_deploy_uid" ] && [ -n "$api_svc_uid" ] || die "phoenix-api uids are empty"

k annotate namespace "$NS" \
  "ledger.internal/api-deploy-uid-hash=$(hash_uid "$api_deploy_uid")" \
  "ledger.internal/api-svc-uid-hash=$(hash_uid "$api_svc_uid")" \
  --overwrite >/dev/null \
  || die "could not annotate namespace $NS with object uid hashes"

mark "phoenix-api Deployment and Service are Ready in $NS; waiting for trainee to create Pod phoenix-resolver"

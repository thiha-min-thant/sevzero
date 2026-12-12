#!/usr/bin/env bash
# Sets up k8s/networking/broken-ingress-route: installs the NGINX Ingress
# controller (IngressClass nginx), deploys phoenix-api behind Service
# phoenix-api:8080, deploys phoenix-web probing http://api.ledger.internal/hostname
# through the controller, and applies Ingress phoenix-ingress pointing at the
# wrong backend Service name and port (phoenix-api-svc:80). Waits for
# phoenix-web to log failing HTTP calls. Host script: bash 3.2, kubectl only.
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
  kubectl --request-timeout=10s -n nginx-ingress get all >&2 || true
  kubectl --request-timeout=10s -n "$NS" get all,ingress >&2 || true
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

kubectl wait --for=condition=Ready nodes --all --timeout="$(budget 60)s" >/dev/null \
  || die "node did not become Ready"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/05-nginx-ingress.yaml >/dev/null || die "could not install NGINX Ingress controller"
k apply -f manifests/10-phoenix-api.yaml >/dev/null || die "could not apply phoenix-api"
k apply -f manifests/20-phoenix-web.yaml >/dev/null || die "could not apply phoenix-web"
k apply -f manifests/30-phoenix-ingress.yaml >/dev/null || die "could not apply phoenix-ingress"

api_uid=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.uid}') || die "could not read phoenix-api uid"
web_uid=$(k -n "$NS" get deploy phoenix-web -o jsonpath='{.metadata.uid}') || die "could not read phoenix-web uid"
svc_uid=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.uid}') || die "could not read phoenix-api Service uid"
ing_uid=$(k -n "$NS" get ingress phoenix-ingress -o jsonpath='{.metadata.uid}') || die "could not read phoenix-ingress uid"
ctrl_uid=$(k -n nginx-ingress get deploy nginx-ingress -o jsonpath='{.metadata.uid}') || die "could not read nginx-ingress uid"
for v in "$api_uid" "$web_uid" "$svc_uid" "$ing_uid" "$ctrl_uid"; do
  [ -n "$v" ] || die "an object uid was empty"
done

k annotate namespace "$NS" \
  "ledger.internal/api-uid-hash=$(hash_uid "$api_uid")" \
  "ledger.internal/web-uid-hash=$(hash_uid "$web_uid")" \
  "ledger.internal/svc-uid-hash=$(hash_uid "$svc_uid")" \
  "ledger.internal/ing-uid-hash=$(hash_uid "$ing_uid")" \
  "ledger.internal/ctrl-uid-hash=$(hash_uid "$ctrl_uid")" \
  --overwrite >/dev/null || die "could not record uid hashes on namespace $NS"

kubectl -n nginx-ingress rollout status deploy/nginx-ingress --timeout="$(budget 150)s" >/dev/null \
  || die "nginx-ingress controller did not roll out"
mark "NGINX Ingress controller ready"

for d in phoenix-api phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null \
    || die "$d did not roll out"
done

wait_log phoenix-web 'http=fail\(' 30 || die "phoenix-web is not logging HTTP failures through the broken Ingress"
mark "workloads ready; phoenix-web fails through phoenix-ingress until backend Service and port are fixed"

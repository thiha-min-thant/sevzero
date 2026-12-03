#!/usr/bin/env bash
# Prepares the starting state for k8s/gateway/backend-tls: phoenix-api serves
# HTTPS only on port 8443 using a private PKI certificate for
# api-backend.ledger.internal, its CA is published in immutable ConfigMap
# ledger-backend-ca (ca.crt), and Gateway phoenix-edge + HTTPRoute phoenix-api
# currently forward plain HTTP to phoenix-api:8443 so every request from
# phoenix-web fails (HTTP 400/502). Host script: bash 3.2, kubectl, openssl.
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

ADDON="$SEV_SCENARIO_DIR/../../_addons/gateway-api"
[ -f "$ADDON/install.sh" ] || die "the Gateway API add-on is not at $ADDON; this scenario needs scenarios/k8s/_addons beside its topic directory"
# shellcheck source=/dev/null
. "$ADDON/install.sh"

command -v openssl >/dev/null 2>&1 || die "openssl is needed on the host to mint the backend certificate for this scenario"

# Mint a private CA and a serverAuth leaf for api-backend.ledger.internal.
# Explicit -sha256 and ec_param_enc:named_curve work identically on stock
# macOS LibreSSL 3.3 and OpenSSL 3.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
openssl req -x509 -sha256 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -pkeyopt ec_param_enc:named_curve -nodes \
  -subj "/O=Ledger Internal PKI/OU=$SEV_NONCE/CN=Ledger Backend CA" -days 3650 \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
  -keyout "$work/ca.key" -out "$work/ca.crt" 2>/dev/null || die "openssl could not create the backend CA"
openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -pkeyopt ec_param_enc:named_curve -nodes \
  -subj "/O=Ledger Internal PKI/OU=$SEV_NONCE/CN=api-backend.ledger.internal" \
  -keyout "$work/tls.key" -out "$work/tls.csr" 2>/dev/null || die "openssl could not create the backend key"
printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:api-backend.ledger.internal\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' > "$work/tls.ext"
openssl x509 -req -sha256 -in "$work/tls.csr" -CA "$work/ca.crt" -CAkey "$work/ca.key" -CAcreateserial \
  -days 90 -extfile "$work/tls.ext" -out "$work/tls.crt" 2>/dev/null || die "openssl could not sign the backend certificate"
rm -f "$work/ca.key"
mark "backend CA and certificate minted"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"

k -n "$NS" create configmap ledger-backend-ca --from-file=ca.crt="$work/ca.crt" >/dev/null \
  || die "could not publish ConfigMap ledger-backend-ca"
k -n "$NS" annotate configmap ledger-backend-ca "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag ConfigMap ledger-backend-ca"
k -n "$NS" patch configmap ledger-backend-ca --type=merge -p '{"immutable":true}' >/dev/null \
  || die "could not freeze ConfigMap ledger-backend-ca"

k -n "$NS" create secret tls phoenix-api-backend-tls --cert="$work/tls.crt" --key="$work/tls.key" >/dev/null \
  || die "could not create Secret phoenix-api-backend-tls"
k -n "$NS" annotate secret phoenix-api-backend-tls "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Secret phoenix-api-backend-tls"
k -n "$NS" patch secret phoenix-api-backend-tls --type=merge -p '{"immutable":true}' >/dev/null \
  || die "could not freeze Secret phoenix-api-backend-tls"

k apply -f manifests/10-phoenix-api.yaml -f manifests/20-phoenix-web.yaml >/dev/null \
  || die "could not apply the workloads"
# Tag Deployments once (generation becomes 2) and the Service.
k -n "$NS" annotate deploy phoenix-api phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"
k -n "$NS" annotate svc phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Service phoenix-api"

install_gateway_api "$ADDON"
kubectl wait --for=condition=Established --timeout="$(budget 60)s" \
  crd/backendtlspolicies.gateway.networking.k8s.io >/dev/null \
  || gateway_api_die "the BackendTLSPolicy CRD was not established"

k apply -f manifests/30-phoenix-edge.yaml -f manifests/40-phoenix-api-route.yaml >/dev/null \
  || die "could not create the Gateway and HTTPRoute"
# Neither is to be edited: nonce and generation 1 (annotations do not move a
# custom resource's generation).
k -n "$NS" annotate gateway phoenix-edge "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Gateway phoenix-edge"
k -n "$NS" annotate httproute phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag HTTPRoute phoenix-api"

kubectl -n "$NS" wait --for=condition=Programmed gateway/phoenix-edge --timeout="$(budget 150)s" >/dev/null \
  || gateway_api_die "Gateway phoenix-edge was not programmed"
for d in phoenix-api phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done

wait_log phoenix-web 'api=fail\(http (400|502),' 40 \
  || gateway_api_die "phoenix-web never showed plain HTTP failing against the HTTPS backend: $(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)"
mark "phoenix-api serves HTTPS on 8443; Gateway sends plain HTTP and phoenix-web sees 400/502"

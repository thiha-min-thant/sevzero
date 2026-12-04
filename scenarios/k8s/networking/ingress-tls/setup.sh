#!/usr/bin/env bash
# Prepares the starting state for k8s/networking/ingress-tls: an NGINX Ingress
# controller (IngressClass nginx), phoenix-api behind Service phoenix-api:8080,
# an immutable CA ConfigMap (ledger-edge-ca) and immutable TLS Secret
# (api-ledger-internal-tls) for api.ledger.internal, and phoenix-web probing
# https://api.ledger.internal/hostname through the Ingress controller. Nothing
# is broken; the trainee creates Ingress phoenix-ingress. Host script: bash 3.2,
# kubectl, openssl.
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
sha256_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | sha256sum)
  else
    digest=$(printf '%s' "$1" | shasum -a 256)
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

command -v openssl >/dev/null 2>&1 || die "openssl is needed on the host to mint the certificate for this scenario"

kubectl wait --for=condition=Ready nodes --all --timeout="$(budget 60)s" >/dev/null \
  || die "node did not become Ready"

# Mint a self-signed CA and a serverAuth leaf certificate for
# api.ledger.internal. Flags are the subset LibreSSL (stock macOS) and
# OpenSSL 3 both accept.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -subj "/O=Ledger Internal PKI/OU=$SEV_NONCE/CN=Ledger Edge CA" -days 3650 \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
  -keyout "$work/ca.key" -out "$work/ca.pem" 2>/dev/null || die "openssl could not create the CA"
openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -subj "/O=Ledger Internal PKI/OU=$SEV_NONCE/CN=api.ledger.internal" \
  -keyout "$work/tls.key" -out "$work/tls.csr" 2>/dev/null || die "openssl could not create the leaf key"
printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:api.ledger.internal\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' > "$work/tls.ext"
openssl x509 -req -in "$work/tls.csr" -CA "$work/ca.pem" -CAkey "$work/ca.key" -CAcreateserial \
  -days 90 -extfile "$work/tls.ext" -out "$work/tls.pem" 2>/dev/null || die "openssl could not sign the leaf certificate"
mark "certificate minted for api.ledger.internal"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/05-nginx-ingress.yaml >/dev/null || die "could not install NGINX Ingress controller"

# Create, tag, and lock the TLS Secret and CA ConfigMap as immutable so their
# contents cannot be edited in place. Also store content hashes with the nonce
# on the namespace so recreating them fails check.sh.
k -n "$NS" create secret tls api-ledger-internal-tls --cert="$work/tls.pem" --key="$work/tls.key" >/dev/null \
  || die "could not create Secret api-ledger-internal-tls"
k -n "$NS" annotate secret api-ledger-internal-tls "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Secret api-ledger-internal-tls"
k -n "$NS" patch secret api-ledger-internal-tls --type merge -p '{"immutable":true}' >/dev/null \
  || die "could not mark Secret api-ledger-internal-tls immutable"

k -n "$NS" create configmap ledger-edge-ca --from-file=ca.pem="$work/ca.pem" >/dev/null \
  || die "could not create ConfigMap ledger-edge-ca"
k -n "$NS" annotate configmap ledger-edge-ca "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag ConfigMap ledger-edge-ca"
k -n "$NS" patch configmap ledger-edge-ca --type merge -p '{"immutable":true}' >/dev/null \
  || die "could not mark ConfigMap ledger-edge-ca immutable"

cert_b64=$(k -n "$NS" get secret api-ledger-internal-tls -o jsonpath='{.data.tls\.crt}') || die "could not read tls.crt"
ca_pem=$(k -n "$NS" get configmap ledger-edge-ca -o jsonpath='{.data.ca\.pem}') || die "could not read ca.pem"
k annotate namespace "$NS" \
  "ledger.internal/instance=$SEV_NONCE" \
  "ledger.internal/cert-hash=$(sha256_of "$SEV_NONCE:$cert_b64")" \
  "ledger.internal/ca-hash=$(sha256_of "$SEV_NONCE:$ca_pem")" \
  --overwrite >/dev/null || die "could not record PKI hashes on namespace $NS"

k apply -f manifests/10-phoenix-api.yaml -f manifests/20-phoenix-web.yaml >/dev/null \
  || die "could not apply phoenix-api and phoenix-web"
k -n "$NS" annotate deploy phoenix-api phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Deployments in $NS"

kubectl -n nginx-ingress rollout status deploy/nginx-ingress --timeout="$(budget 150)s" >/dev/null \
  || die "nginx-ingress controller did not roll out"
mark "NGINX Ingress controller ready"

for d in phoenix-api phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null \
    || die "$d did not roll out"
done

wait_log phoenix-web 'https=fail\(' 30 || die "phoenix-web is not logging TLS failures before Ingress creation"
mark "controller and workloads ready; phoenix-web fails TLS until Ingress phoenix-ingress is created"

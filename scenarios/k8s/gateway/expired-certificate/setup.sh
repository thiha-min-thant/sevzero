#!/usr/bin/env bash
# Injects the fault for k8s/gateway/expired-certificate: the Gateway's HTTPS
# listener uses Secret api-ledger-internal-tls, whose leaf certificate has
# already expired, while the PKI team has staged a valid renewal under the
# same CA in api-ledger-internal-tls-next. Plain HTTP keeps working; verified
# HTTPS fails. Host script: bash 3.2, kubectl, openssl.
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

ADDON="$SEV_SCENARIO_DIR/../../_addons/gateway-api"
[ -f "$ADDON/install.sh" ] || die "the Gateway API add-on is not at $ADDON; this scenario needs scenarios/k8s/_addons beside its topic directory"
# shellcheck source=/dev/null
. "$ADDON/install.sh"

command -v openssl >/dev/null 2>&1 || die "openssl is needed on the host to mint certificates for this scenario"

# Mint one CA, one already-expired leaf (via openssl ca -startdate/-enddate,
# which both LibreSSL on macOS and OpenSSL 3 accept) and one valid renewal.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/newcerts"
: > "$work/index.txt"
echo 1000 > "$work/serial"
cat > "$work/ca.cnf" <<EOF
[ca]
default_ca = CA_default
[CA_default]
dir = $work
database = $work/index.txt
new_certs_dir = $work/newcerts
serial = $work/serial
certificate = $work/ca.pem
private_key = $work/ca.key
default_md = sha256
policy = policy_any
copy_extensions = none
[policy_any]
organizationName = optional
organizationalUnitName = optional
commonName = supplied
[leaf_ext]
basicConstraints = CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = DNS:api.ledger.internal
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
EOF

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -subj "/O=Ledger Internal PKI/OU=$SEV_NONCE/CN=Ledger Edge CA" -days 3650 \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
  -keyout "$work/ca.key" -out "$work/ca.pem" 2>/dev/null || die "openssl could not create the CA"

openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -subj "/O=Ledger Internal PKI/OU=$SEV_NONCE/CN=api.ledger.internal" \
  -keyout "$work/expired.key" -out "$work/expired.csr" 2>/dev/null || die "openssl could not create the expired key"
openssl ca -batch -notext -config "$work/ca.cnf" -extensions leaf_ext \
  -startdate 20250101000000Z -enddate 20250601000000Z \
  -in "$work/expired.csr" -out "$work/expired.pem" 2>/dev/null || die "openssl could not sign the expired certificate"

openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -subj "/O=Ledger Internal PKI/OU=$SEV_NONCE/CN=api.ledger.internal" \
  -keyout "$work/next.key" -out "$work/next.csr" 2>/dev/null || die "openssl could not create the renewal key"
printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:api.ledger.internal\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' > "$work/tls.ext"
openssl x509 -req -in "$work/next.csr" -CA "$work/ca.pem" -CAkey "$work/ca.key" -CAcreateserial \
  -days 90 -extfile "$work/tls.ext" -out "$work/next.pem" 2>/dev/null || die "openssl could not sign the renewal certificate"
rm -f "$work/ca.key"
mark "expired and renewed certificates minted"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k -n "$NS" create configmap ledger-edge-ca --from-file=ca.pem="$work/ca.pem" >/dev/null || die "could not publish the CA"
k -n "$NS" annotate configmap ledger-edge-ca "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the CA"
k -n "$NS" patch configmap ledger-edge-ca --type=merge -p '{"immutable":true}' >/dev/null || die "could not freeze the CA"

k -n "$NS" create secret tls api-ledger-internal-tls-next --cert="$work/next.pem" --key="$work/next.key" >/dev/null \
  || die "could not create the staged renewal Secret"
k -n "$NS" annotate secret api-ledger-internal-tls-next "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the staged renewal Secret"
k -n "$NS" patch secret api-ledger-internal-tls-next --type=merge -p '{"immutable":true}' >/dev/null \
  || die "could not freeze the staged renewal Secret"

k -n "$NS" create secret tls api-ledger-internal-tls --cert="$work/expired.pem" --key="$work/expired.key" >/dev/null \
  || die "could not create the expired TLS Secret"

k apply -f manifests/10-phoenix-api.yaml -f manifests/20-phoenix-web.yaml >/dev/null || die "could not apply the workloads"
k -n "$NS" annotate deploy phoenix-api phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"
install_gateway_api "$ADDON"

k apply -f manifests/30-phoenix-edge.yaml -f manifests/40-phoenix-api-route.yaml >/dev/null \
  || die "could not create the Gateway and its route"
# Neither is to be edited: nonce, and generation 1 (annotations do not move
# a custom resource's generation).
k -n "$NS" annotate gateway phoenix-edge "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the Gateway"
k -n "$NS" annotate httproute phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the HTTPRoute"
for d in phoenix-api phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done
kubectl -n "$NS" wait --for=condition=Programmed gateway/phoenix-edge --timeout="$(budget 150)s" >/dev/null \
  || gateway_api_die "Gateway phoenix-edge was not programmed"

wait_log phoenix-web 'https=fail\(.*\) http=ok' 40 \
  || gateway_api_die "phoenix-web never showed plain HTTP working and HTTPS failing: $(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)"
mark "plain HTTP answers; HTTPS fails on the expired certificate"

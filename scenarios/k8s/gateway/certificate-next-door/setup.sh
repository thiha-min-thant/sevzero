#!/usr/bin/env bash
# Injects the fault for k8s/gateway/certificate-next-door: the Gateway's
# HTTPS listener refers to a Secret in another namespace, and that
# namespace has not granted the reference. The listener is refused and
# nothing answers on 443. Runs on the host with kubectl and openssl,
# written for bash 3.2.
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

command -v openssl >/dev/null 2>&1 || die "openssl is needed on the host to mint the certificate for this scenario"

# A CA and a serverAuth leaf for api.ledger.internal. Flags are the subset
# LibreSSL (stock macOS) and OpenSSL 3 both take.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -subj "/O=Ledger Internal PKI/OU=$SEV_NONCE/CN=Ledger Edge CA" -days 3650 \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
  -keyout "$work/ca.key" -out "$work/ca.pem" 2>/dev/null || die "openssl could not create the CA"
openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -subj "/O=Ledger Internal PKI/OU=$SEV_NONCE/CN=api.ledger.internal" \
  -keyout "$work/tls.key" -out "$work/tls.csr" 2>/dev/null || die "openssl could not create the key"
printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:api.ledger.internal\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' > "$work/tls.ext"
openssl x509 -req -in "$work/tls.csr" -CA "$work/ca.pem" -CAkey "$work/ca.key" -CAcreateserial \
  -days 90 -extfile "$work/tls.ext" -out "$work/tls.pem" 2>/dev/null || die "openssl could not sign the certificate"
mark "certificate minted"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
CERTS=ledger-certs
k -n "$CERTS" create secret tls api-ledger-internal-tls --cert="$work/tls.pem" --key="$work/tls.key" >/dev/null \
  || die "could not create the Secret"
# Another team's key pair in the same namespace: a grant has to name the one
# Secret, or it opens this one too.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -subj "/O=Ledger Internal PKI/OU=$SEV_NONCE/CN=vault.ledger.internal" -days 90 \
  -keyout "$work/vault.key" -out "$work/vault.pem" 2>/dev/null || die "openssl could not create the second key pair"
k -n "$CERTS" create secret tls phoenix-vault-tls --cert="$work/vault.pem" --key="$work/vault.key" >/dev/null \
  || die "could not create the second Secret"
k -n "$NS" create configmap ledger-edge-ca --from-file=ca.pem="$work/ca.pem" >/dev/null || die "could not publish the CA"
k apply -f manifests/10-phoenix-api.yaml -f manifests/20-phoenix-web.yaml >/dev/null || die "could not apply the workloads"
# The nonce on a Deployment lets check.sh tell the deployed object from a
# recreated look-alike; this is its only update, so metadata.generation is 2.
k -n "$NS" annotate deploy phoenix-api phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"
k -n "$CERTS" annotate secret api-ledger-internal-tls phoenix-vault-tls "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Secrets"
install_gateway_api "$ADDON"

k apply -f manifests/30-phoenix-edge.yaml -f manifests/40-phoenix-api-route.yaml >/dev/null || die "could not create the Gateway and its route"
# Neither is to be edited: nonce, and generation 1 (annotations do not move
# a custom resource's generation).
k -n "$NS" annotate gateway phoenix-edge "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the Gateway"
k -n "$NS" annotate httproute phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the HTTPRoute"
for d in phoenix-api phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done

# The symptom, from both ends: the controller refuses the listener's
# reference, and the caller gets no answer over HTTPS.
reason=""
for _ in $(seq 1 40); do
  reason=$(k -n "$NS" get gateway phoenix-edge -o jsonpath='{.status.listeners[?(@.name=="https")].conditions[?(@.type=="ResolvedRefs")].reason}' 2>/dev/null || true)
  if [ "$reason" = "RefNotPermitted" ]; then break; fi
  sleep 3
done
[ "$reason" = "RefNotPermitted" ] || gateway_api_die "the https listener's reference was not refused as RefNotPermitted (found: ${reason:-no condition}): $(k -n "$NS" get gateway phoenix-edge -o jsonpath='{.status}' 2>/dev/null || true)"
wait_log phoenix-web 'https=fail\(' 30 || gateway_api_die "phoenix-web never showed HTTPS failing"
mark "the https listener's certificate reference is not permitted; HTTPS gets no answer"

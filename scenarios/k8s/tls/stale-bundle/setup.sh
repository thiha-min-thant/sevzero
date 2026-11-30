#!/usr/bin/env bash
# Plants k8s/tls/stale-bundle: mints two PKI hierarchies for this session on
# the host (old G1, new G2; the CA keys never reach the cluster and are
# deleted here), gives the archive a G1 chain and the gateway a G2 chain,
# the reporter a bundle with the G1 root alone, publishes the G2 root in the
# pki namespace, and waits for the reporter to fail against the gateway
# while the archive still works. Host script: bash 3.2, kubectl, openssl.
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
  kubectl --request-timeout=10s -n "$NS" get all,cm,secret >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}

# A PKI hierarchy under $1 with label $2: root (key deleted at once), issuing
# CA. Flags are the subset LibreSSL (stock macOS) and OpenSSL 3 both take.
mkpki() {
  local dir=$1 label=$2
  mkdir -p "$dir"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -subj "/O=Ledger Internal PKI/OU=$SEV_NONCE/CN=Ledger Root CA $label" -days 3650 \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout "$dir/root.key" -out "$dir/root.pem" 2>/dev/null
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -subj "/O=Ledger Internal PKI/OU=$SEV_NONCE/CN=Ledger Issuing CA $label" \
    -keyout "$dir/issuing.key" -out "$dir/issuing.csr" 2>/dev/null
  printf 'basicConstraints=critical,CA:TRUE,pathlen:0\nkeyUsage=critical,keyCertSign,cRLSign\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' > "$dir/issuing.ext"
  openssl x509 -req -in "$dir/issuing.csr" -CA "$dir/root.pem" -CAkey "$dir/root.key" -CAcreateserial \
    -days 1825 -extfile "$dir/issuing.ext" -out "$dir/issuing.pem" 2>/dev/null
  rm -f "$dir/root.key" "$dir/issuing.csr"
}
# mkleaf <dir> <out-prefix> <service>: a serverAuth leaf for the Service's
# in-cluster names, signed by the issuing CA in <dir>; writes the full chain.
mkleaf() {
  local dir=$1 out=$2 svc=$3
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -subj "/O=Ledger Internal PKI/OU=$SEV_NONCE/CN=$svc.$NS.svc.cluster.local" \
    -keyout "$out.key" -out "$out.csr" 2>/dev/null
  printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:%s.%s.svc.cluster.local,DNS:%s.%s.svc,DNS:%s\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' \
    "$svc" "$NS" "$svc" "$NS" "$svc" > "$out.ext"
  openssl x509 -req -in "$out.csr" -CA "$dir/issuing.pem" -CAkey "$dir/issuing.key" -CAcreateserial \
    -days 90 -extfile "$out.ext" -out "$out.leaf.pem" 2>/dev/null
  cat "$out.leaf.pem" "$dir/issuing.pem" > "$out.pem"
  rm -f "$out.csr" "$out.ext" "$out.leaf.pem"
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkpki "$work/g1" G1
mkpki "$work/g2" G2
mkleaf "$work/g1" "$work/archive" phoenix-archive
mkleaf "$work/g2" "$work/gateway" phoenix-gateway
mark "PKI minted"

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create the namespaces"
k -n "$NS" create secret tls phoenix-gateway-tls --cert="$work/gateway.pem" --key="$work/gateway.key" >/dev/null \
  || die "could not create the gateway's Secret"
k -n "$NS" create secret tls phoenix-archive-tls --cert="$work/archive.pem" --key="$work/archive.key" >/dev/null \
  || die "could not create the archive's Secret"
k -n "$NS" create configmap ledger-ca-bundle --from-file=ca.crt="$work/g1/root.pem" >/dev/null \
  || die "could not create the trust bundle"
cat > "$work/README" <<'NOTE'
Published by the PKI rollout on the night of the root rotation.
Add ledger-root-ca-g2.pem to every trust bundle; the old root stays
until every service has renewed under the new hierarchy (archive: Friday).
NOTE
k -n pki create configmap ledger-root-ca-g2 --from-file=ledger-root-ca-g2.pem="$work/g2/root.pem" --from-file=README="$work/README" >/dev/null \
  || die "could not publish the new root"
rm -rf "$work/g1/issuing.key" "$work/g2/issuing.key"   # nobody can mint certificates from here on

k apply -f manifests/10-phoenix-gateway.yaml -f manifests/10-phoenix-archive.yaml -f manifests/20-phoenix-reporter.yaml >/dev/null \
  || die "could not apply the Deployments"
# The nonce on each Deployment lets check.sh tell the deployed objects from
# recreated look-alikes; for the gateway and the archive this is the only
# update, so their metadata.generation is 2.
for app in phoenix-gateway phoenix-archive phoenix-reporter; do
  k -n "$NS" annotate deploy "$app" "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
    || die "could not tag $app"
done
for app in phoenix-gateway phoenix-archive phoenix-reporter; do
  kubectl -n "$NS" rollout status "deploy/$app" --timeout="$(budget 120)s" >/dev/null || die "$app did not roll out"
done
mark "deployed"

# The state the trainee meets: the archive verifies, the gateway does not.
for _ in $(seq 1 40); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  recent=$(k -n "$NS" logs deploy/phoenix-reporter --tail=4 2>/dev/null || true)
  if printf '%s\n' "$recent" | grep 'phoenix-gateway FAIL: .*unable to get local issuer' >/dev/null \
     && printf '%s\n' "$recent" | grep 'phoenix-archive ok' >/dev/null; then
    mark "the reporter fails against the gateway and verifies the archive"
    exit 0
  fi
  sleep 3
done
die "the reporter never showed the expected split (last lines: ${recent:-none})"

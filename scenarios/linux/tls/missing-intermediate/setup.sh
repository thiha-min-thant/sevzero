#!/usr/bin/env bash
# Plants linux/tls/missing-intermediate: mints the session's PKI, installs
# the leaf alone as the gateway's server.pem (the issuing CA's certificate
# delivered beside it, as the PKI team does), gives the reporter the root
# alone, starts both, and waits for the reporter to fail verification.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

TLS=/etc/phoenix-gateway/tls
BUNDLE=/etc/phoenix-reporter/ca-bundle.pem
STATUS=/var/lib/phoenix-reporter/status/phoenix-reporter.status

# Mints a PKI for this session under $1: root (offline: its key is deleted),
# issuing CA, and a leaf for phoenix-gateway.internal. The nonce goes into
# every subject so the certificates are visibly this session's.
# Usage: mkpki <dir> <label> ; produces root.pem issuing.pem issuing.key leaf.pem leaf.key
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
# mkleaf <dir> <out-prefix> [extra x509 args...]: a serverAuth leaf for
# phoenix-gateway.internal signed by the issuing CA in <dir>.
mkleaf() {
  local dir=$1 out=$2; shift 2
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -subj "/O=Ledger Internal PKI/OU=$SEV_NONCE/CN=phoenix-gateway.internal" \
    -keyout "$out.key" -out "$out.csr" 2>/dev/null
  printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:phoenix-gateway.internal\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' > "$out.ext"
  openssl x509 -req -in "$out.csr" -CA "$dir/issuing.pem" -CAkey "$dir/issuing.key" -CAcreateserial \
    -extfile "$out.ext" -out "$out.pem" "$@" 2>/dev/null
  rm -f "$out.csr" "$out.ext"
}
fp() { openssl x509 -in "$1" -noout -fingerprint -sha256 | sed 's/.*=//'; }

work=$(mktemp -d)
mkpki "$work" "G1"
mkleaf "$work" "$work/leaf" -days 90

install -m 0644 "$work/leaf.pem" "$TLS/server.pem"       # the leaf alone: the incident
install -m 0600 "$work/leaf.key" "$TLS/server.key"
install -m 0644 "$work/issuing.pem" "$TLS/issuing-ca.pem" # delivered beside it, never served
install -m 0644 "$work/root.pem" "$BUNDLE"                # the reporter pins the root alone
root_fp=$(fp "$work/root.pem")
leaf_fp=$(fp "$work/leaf.pem")
rm -rf "$work"   # the issuing CA key leaves with it: nobody on this host can mint certificates

# The nonce rides on both original processes so check.sh can tell them from
# restarts (the gateway's restart is expected; the reporter's is not). The
# reporter also carries the PKI's fingerprints: an environment the trainee
# cannot edit, paired with a start time they cannot forge.
PHOENIX_GATEWAY_INSTANCE="$SEV_NONCE" \
  setsid nohup /usr/local/lib/phoenix-gateway/phoenix-gateway </dev/null >/dev/null 2>&1 &
PHOENIX_REPORTER_INSTANCE="$SEV_NONCE" LEDGER_PKI_ROOT_SHA256="$root_fp" LEDGER_PKI_LEAF_SHA256="$leaf_fp" \
  setsid nohup /usr/local/lib/phoenix-reporter/phoenix-reporter </dev/null >/dev/null 2>&1 &

for _ in $(seq 1 20); do
  if grep -q '^fail curl=60 ' "$STATUS" 2>/dev/null; then
    exit 0
  fi
  sleep 2
done
echo "setup: the reporter never failed verification" >&2
ps -ef --forest >&2 || true
cat "$STATUS" /var/log/phoenix-reporter/phoenix-reporter.log >&2 2>/dev/null || true
exit 1

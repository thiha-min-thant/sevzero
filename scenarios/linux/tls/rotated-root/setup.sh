#!/usr/bin/env bash
# Plants linux/tls/rotated-root: two PKI hierarchies for this session, the
# old one (G1) and the new one (G2). The archive serves a G1 chain, the
# gateway a G2 chain, and the reporter's bundle holds the G1 root alone;
# the G2 root was dropped by the rollout but never merged. Waits for the
# reporter to fail against the gateway while the archive still works.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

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
# mkleaf <dir> <out-prefix> <hostname> [extra x509 args...]: a serverAuth
# leaf for <hostname> signed by the issuing CA in <dir>.
mkleaf() {
  local dir=$1 out=$2 host=$3; shift 3
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -subj "/O=Ledger Internal PKI/OU=$SEV_NONCE/CN=$host" \
    -keyout "$out.key" -out "$out.csr" 2>/dev/null
  printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:%s\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' "$host" > "$out.ext"
  openssl x509 -req -in "$out.csr" -CA "$dir/issuing.pem" -CAkey "$dir/issuing.key" -CAcreateserial \
    -extfile "$out.ext" -out "$out.pem" "$@" 2>/dev/null
  rm -f "$out.csr" "$out.ext"
}
fp() { openssl x509 -in "$1" -noout -fingerprint -sha256 | sed 's/.*=//'; }

work=$(mktemp -d)
mkpki "$work/g1" "G1"
mkpki "$work/g2" "G2"
mkleaf "$work/g1" "$work/archive" phoenix-archive.internal -days 90
mkleaf "$work/g2" "$work/gateway" phoenix-gateway.internal -days 90

# The archive: old hierarchy, full chain. The gateway: new hierarchy, full chain.
cat "$work/archive.pem" "$work/g1/issuing.pem" > /etc/phoenix-archive/tls/server.pem
install -m 0600 "$work/archive.key" /etc/phoenix-archive/tls/server.key
cat "$work/gateway.pem" "$work/g2/issuing.pem" > /etc/phoenix-gateway/tls/server.pem
install -m 0600 "$work/gateway.key" /etc/phoenix-gateway/tls/server.key
# The reporter: the old root alone; the new root delivered, not merged.
install -m 0644 "$work/g1/root.pem" "$BUNDLE"
install -m 0644 "$work/g2/root.pem" /etc/phoenix-reporter/incoming/ledger-root-ca-g2.pem
cat > /etc/phoenix-reporter/incoming/README <<'NOTE'
Dropped by the PKI rollout on the night of the root rotation.
Merge into ca-bundle.pem on each host; the old root stays until every
service has renewed under the new hierarchy (archive: Friday).
NOTE
old_fp=$(fp "$work/g1/root.pem")
new_fp=$(fp "$work/g2/root.pem")
rm -rf "$work"   # the issuing keys leave with it: nobody on this host can mint certificates

# The nonce rides on all three original processes: none of them is to be
# restarted. The reporter also carries both roots' fingerprints, an
# environment the trainee cannot edit, paired with a start time they
# cannot forge.
PHOENIX_GATEWAY_INSTANCE="$SEV_NONCE" \
  setsid nohup /usr/local/lib/phoenix-gateway/phoenix-gateway </dev/null >/dev/null 2>&1 &
PHOENIX_ARCHIVE_INSTANCE="$SEV_NONCE" \
  setsid nohup /usr/local/lib/phoenix-archive/phoenix-archive </dev/null >/dev/null 2>&1 &
PHOENIX_REPORTER_INSTANCE="$SEV_NONCE" LEDGER_PKI_OLD_ROOT_SHA256="$old_fp" LEDGER_PKI_NEW_ROOT_SHA256="$new_fp" \
  setsid nohup /usr/local/lib/phoenix-reporter/phoenix-reporter </dev/null >/dev/null 2>&1 &

for _ in $(seq 1 20); do
  if grep -q '^phoenix-gateway=fail(curl=60) phoenix-archive=ok ' "$STATUS" 2>/dev/null; then
    exit 0
  fi
  sleep 2
done
echo "setup: expected the gateway pull to fail and the archive pull to succeed" >&2
ps -ef --forest >&2 || true
cat "$STATUS" /var/log/phoenix-reporter/phoenix-reporter.log >&2 2>/dev/null || true
exit 1

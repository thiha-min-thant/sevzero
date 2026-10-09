#!/usr/bin/env bash
# Plants linux/tls/renewed-not-installed: mints the session's PKI, installs
# an already-expired leaf as the gateway's certificate, stages the renewed
# certificate and key where wren-certd left them when its install step
# failed, and waits for the reporter to fail on expiry.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

TLS=/etc/phoenix-gateway/tls
BUNDLE=/etc/phoenix-reporter/ca-bundle.pem
STATUS=/var/lib/phoenix-reporter/status/phoenix-reporter.status
STAGED=/var/lib/wren-certd/staged
CERTD_LOG=/var/log/wren-certd/wren-certd.log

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
mkpki "$work" "G1"
# The expired leaf: issued 390 days ago for a year and a day, expired yesterday.
mkleaf "$work" "$work/expired" phoenix-gateway.internal \
  -not_before "$(date -u -d '-390 days' +%Y%m%d%H%M%SZ)" -not_after "$(date -u -d '-1 day' +%Y%m%d%H%M%SZ)"
# The renewal: issued last month for 90 days, with a fresh key.
mkleaf "$work" "$work/renewed" phoenix-gateway.internal \
  -not_before "$(date -u -d '-30 days' +%Y%m%d%H%M%SZ)" -not_after "$(date -u -d '+60 days' +%Y%m%d%H%M%SZ)"

cat "$work/expired.pem" "$work/issuing.pem" > "$TLS/server.pem"
install -m 0600 "$work/expired.key" "$TLS/server.key"
cat "$work/renewed.pem" "$work/issuing.pem" > "$STAGED/server.pem"
install -m 0600 "$work/renewed.key" "$STAGED/server.key"
install -m 0644 "$work/root.pem" "$BUNDLE"
serial=$(openssl x509 -in "$work/renewed.pem" -noout -serial | sed 's/.*=//')
expires=$(openssl x509 -in "$work/renewed.pem" -noout -enddate | sed 's/.*=//')
cat > "$CERTD_LOG" <<LOG
$(date -u -d '-30 days' +%Y-%m-%dT02:00:11Z) renew phoenix-gateway.internal: issued serial $serial, expires $expires
$(date -u -d '-30 days' +%Y-%m-%dT02:00:11Z) renew phoenix-gateway.internal: staged full chain and key under $STAGED
$(date -u -d '-30 days' +%Y-%m-%dT02:00:12Z) install phoenix-gateway.internal: lock /run/lock/cert-deploy held by cert-deploy (pid 2117), giving up; rerun the install step
LOG
root_fp=$(fp "$work/root.pem")
renewed_fp=$(fp "$work/renewed.pem")
rm -rf "$work"   # the issuing CA key leaves with it: nobody on this host can mint certificates

# The nonce rides on both original processes (the gateway's restart is
# expected; the reporter's is not). The reporter also carries the PKI's
# fingerprints: an environment the trainee cannot edit, paired with a start
# time they cannot forge.
PHOENIX_GATEWAY_INSTANCE="$SEV_NONCE" \
  setsid nohup /usr/local/lib/phoenix-gateway/phoenix-gateway </dev/null >/dev/null 2>&1 &
PHOENIX_REPORTER_INSTANCE="$SEV_NONCE" LEDGER_PKI_ROOT_SHA256="$root_fp" LEDGER_PKI_RENEWED_SHA256="$renewed_fp" \
  setsid nohup /usr/local/lib/phoenix-reporter/phoenix-reporter </dev/null >/dev/null 2>&1 &

for _ in $(seq 1 20); do
  if grep -q '^fail curl=60 ' "$STATUS" 2>/dev/null && grep -q 'expired' /var/log/phoenix-reporter/phoenix-reporter.log 2>/dev/null; then
    exit 0
  fi
  sleep 2
done
echo "setup: the reporter never failed on expiry" >&2
ps -ef --forest >&2 || true
cat "$STATUS" /var/log/phoenix-reporter/phoenix-reporter.log >&2 2>/dev/null || true
exit 1

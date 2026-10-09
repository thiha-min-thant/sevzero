#!/usr/bin/env bash
# Plants linux/tls/served-not-stored: mints the session's PKI, starts the
# gateway with the game-day certificate (the flag in its subject's OU), then
# overwrites the files on disk with the ordinary certificate the way this
# morning's deploy did. The game-day certificate then exists only in the
# running gateway's memory.
set -euo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_ID:?SEV_SCENARIO_ID must be set}"

TLS=/etc/phoenix-gateway/tls

flag_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$SEV_NONCE" "$SEV_SCENARIO_ID" | sha256sum)
  else
    digest=$(printf '%s:%s' "$SEV_NONCE" "$SEV_SCENARIO_ID" | shasum -a 256)
  fi
  printf 'sev{%s}' "${digest:0:16}"
}
# A ctf environment must never hold the nonce itself: the flag derives from
# it. Identity markers use this one-way token instead.
instance_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:instance' "$SEV_NONCE" | sha256sum)
  else
    digest=$(printf '%s:instance' "$SEV_NONCE" | shasum -a 256)
  fi
  printf '%s' "${digest:0:32}"
}
FLAG=$(flag_of)

# Mints a PKI for this session under $1: root (offline: its key is deleted),
# issuing CA, and a leaf for phoenix-gateway.internal. The nonce goes into
# every subject so the certificates are visibly this session's.
# Usage: mkpki <dir> <label> ; produces root.pem issuing.pem issuing.key leaf.pem leaf.key
mkpki() {
  local dir=$1 label=$2
  mkdir -p "$dir"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -subj "/O=Ledger Internal PKI/OU=Ledger Platform/CN=Ledger Root CA $label" -days 3650 \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout "$dir/root.key" -out "$dir/root.pem" 2>/dev/null
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -subj "/O=Ledger Internal PKI/OU=Ledger Platform/CN=Ledger Issuing CA $label" \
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
    -subj "/O=Ledger Internal PKI/OU=Ledger Platform/CN=$host" \
    -keyout "$out.key" -out "$out.csr" 2>/dev/null
  printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:%s\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' "$host" > "$out.ext"
  openssl x509 -req -in "$out.csr" -CA "$dir/issuing.pem" -CAkey "$dir/issuing.key" -CAcreateserial \
    -extfile "$out.ext" -out "$out.pem" "$@" 2>/dev/null
  rm -f "$out.csr" "$out.ext"
}
fp() { openssl x509 -in "$1" -noout -fingerprint -sha256 | sed 's/.*=//'; }

# mkleaf_ou <dir> <out-prefix> <OU>: like mkleaf, with a chosen OU.
mkleaf_ou() {
  local dir=$1 out=$2 ou=$3
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -subj "/O=Ledger Internal PKI/OU=$ou/CN=phoenix-gateway.internal" \
    -keyout "$out.key" -out "$out.csr" 2>/dev/null
  printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:phoenix-gateway.internal\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' > "$out.ext"
  openssl x509 -req -in "$out.csr" -CA "$dir/issuing.pem" -CAkey "$dir/issuing.key" -CAcreateserial \
    -days 90 -extfile "$out.ext" -out "$out.pem" 2>/dev/null
  rm -f "$out.csr" "$out.ext"
}

work=$(mktemp -d)
mkpki "$work" "G1"
mkleaf_ou "$work" "$work/gameday" "game-day ticket $FLAG"
mkleaf_ou "$work" "$work/ordinary" "production"
gameday_fp=$(fp "$work/gameday.pem")

# Last night: the game-day certificate goes in and the gateway starts with it.
cat "$work/gameday.pem" "$work/issuing.pem" > "$TLS/server.pem"
install -m 0600 "$work/gameday.key" "$TLS/server.key"
env -u SEV_NONCE -u SEV_SESSION_ID PHOENIX_GATEWAY_INSTANCE="$(instance_of)" PHOENIX_GATEWAY_CERT_SHA256="$gameday_fp" \
  setsid nohup /usr/local/lib/phoenix-gateway/phoenix-gateway </dev/null >/dev/null 2>&1 &
for _ in $(seq 1 20); do
  if echo | timeout 3 openssl s_client -connect 127.0.0.1:8443 -servername phoenix-gateway.internal >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

# This morning: the deploy writes the ordinary certificate back. The gateway
# was not restarted, so it still presents last night's.
cat "$work/ordinary.pem" "$work/issuing.pem" > "$TLS/server.pem.new"
mv "$TLS/server.pem.new" "$TLS/server.pem"
install -m 0600 "$work/ordinary.key" "$TLS/server.key.new"
mv "$TLS/server.key.new" "$TLS/server.key"
install -m 0644 "$work/root.pem" "$TLS/root-ca.pem"
rm -rf "$work"   # the game-day certificate, its key and the CA keys are gone from disk

served=$(echo | timeout 5 openssl s_client -connect 127.0.0.1:8443 -servername phoenix-gateway.internal 2>/dev/null \
  | openssl x509 -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//')
if [ "$served" != "$gameday_fp" ]; then
  echo "setup: the gateway does not present the game-day certificate (served ${served:-nothing})" >&2
  ps -ef --forest >&2 || true
  exit 1
fi

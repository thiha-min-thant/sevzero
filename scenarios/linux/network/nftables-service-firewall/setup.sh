#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

instance_of() {
  printf '%s:linux/network/nftables-service-firewall' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

if ! command -v nft >/dev/null 2>&1 || ! command -v socat >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
  apt-get update -qq >/dev/null
  apt-get install -y -qq --no-install-recommends nftables socat curl >/dev/null
fi

# Start phoenix-api (8080) and phoenix-admin (9090) as real systemd services.
cat > /usr/local/bin/phoenix-http-reply <<'EOF'
#!/usr/bin/env bash
body="$1"
# Drain HTTP request headers before responding
while IFS= read -r line; do
  line=${line%$'\r'}
  [[ -z "$line" ]] && break
done
printf 'HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s' "${#body}" "$body"
EOF
chmod 0755 /usr/local/bin/phoenix-http-reply

cat > /usr/local/bin/phoenix-http <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
port="$1"
body="$2"
exec socat "TCP-LISTEN:${port},reuseaddr,fork" "EXEC:/usr/local/bin/phoenix-http-reply ${body}"
EOF
chmod 0755 /usr/local/bin/phoenix-http

cat > /etc/systemd/system/phoenix-api.service <<EOF
[Unit]
Description=Ledger Phoenix API
After=network.target

[Service]
Type=simple
User=sev
ExecStart=/usr/local/bin/phoenix-http 8080 api-ok-${INST}
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/phoenix-admin.service <<EOF
[Unit]
Description=Ledger Phoenix Admin
After=network.target

[Service]
Type=simple
User=sev
ExecStart=/usr/local/bin/phoenix-http 9090 admin-ok-${INST}
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now phoenix-api.service phoenix-admin.service >/dev/null 2>&1
systemctl disable nftables.service >/dev/null 2>&1 || true
nft flush ruleset >/dev/null 2>&1 || true

for _ in $(seq 1 15); do
  a=$(curl -fsS --max-time 2 http://127.0.0.1:8080/ 2>/dev/null || true)
  b=$(curl -fsS --max-time 2 http://127.0.0.1:9090/ 2>/dev/null || true)
  if [[ "$a" == "api-ok-${INST}" && "$b" == "admin-ok-${INST}" ]]; then
    exit 0
  fi
  sleep 1
done

echo "baseline services did not respond (api=${a:-none}, admin=${b:-none})" >&2
exit 1

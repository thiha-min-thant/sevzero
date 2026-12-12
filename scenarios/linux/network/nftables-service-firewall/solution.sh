#!/usr/bin/env bash
set -euo pipefail

cat > /etc/nftables.conf <<'EOF'
#!/usr/sbin/nft -f

flush ruleset

table inet ledger_fw {
    chain input {
        type filter hook input priority 0; policy accept;
        tcp dport 8080 accept
        tcp dport 9090 drop
    }
}
EOF
chmod 0755 /etc/nftables.conf

nft -f /etc/nftables.conf
systemctl enable --now nftables.service >/dev/null 2>&1

#!/usr/bin/env bash
# Reference solution for k8s/networking/egress-gateway. Used only by
# `sev validate`.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumEgressGatewayPolicy
metadata:
  name: reporter-egress
spec:
  selectors:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: ledger
      podSelector:
        matchLabels:
          app: phoenix-reporter
  destinationCIDRs:
    - "198.51.100.50/32"
  egressGateway:
    nodeSelector:
      matchLabels:
        role: egress-gateway
    interface: eth0
EOF

W1_IP=$(kubectl --request-timeout=20s get nodes -l role=workload -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
W2_IP=$(kubectl --request-timeout=20s get nodes -l role=egress-gateway -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')

# Wait until ledger/phoenix-reporter logs two consecutive lines showing
# partner via the egress gateway and other via the workload node.
for _ in $(seq 1 30); do
  lines=$(kubectl --request-timeout=20s -n ledger logs deploy/phoenix-reporter --tail=2 2>/dev/null || true)
  n=0
  while IFS= read -r line; do
    case "$line" in
      *" partner=$W2_IP other=$W1_IP") n=$(( n + 1 )) ;;
    esac
  done <<EOT
$lines
EOT
  if [ "$n" -eq 2 ]; then
    exit 0
  fi
  sleep 2
done
echo "solution: ledger/phoenix-reporter never logged partner=$W2_IP other=$W1_IP" >&2
exit 1

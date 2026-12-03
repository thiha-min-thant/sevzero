#!/usr/bin/env bash
# Reference solution for k8s/networking/multi-interface-pod: creates
# NetworkAttachmentDefinition ledger-storage-net in ledger and attaches it to
# Deployment phoenix-web in place via k8s.v1.cni.cncf.io/networks. Used only
# by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger
k() { kubectl --request-timeout=60s "$@"; }

cat <<'EOF' | k apply -f -
apiVersion: k8s.cni.cncf.io/v1
kind: NetworkAttachmentDefinition
metadata:
  name: ledger-storage-net
  namespace: ledger
spec:
  config: '{
    "cniVersion": "0.3.1",
    "type": "ptp",
    "ipam": {
      "type": "host-local",
      "subnet": "192.168.50.0/24",
      "rangeStart": "192.168.50.20",
      "rangeEnd": "192.168.50.50"
    }
  }'
EOF

k -n "$NS" patch deploy phoenix-web --type=merge \
  -p '{"spec":{"template":{"metadata":{"annotations":{"k8s.v1.cni.cncf.io/networks":"ledger-storage-net"}}}}}'

kubectl -n "$NS" rollout status deploy/phoenix-web --timeout=90s

for _ in $(seq 1 20); do
  if k -n "$NS" logs deploy/phoenix-web --tail=2 2>/dev/null | grep 'primary=ok storage=ok' >/dev/null; then
    exit 0
  fi
  sleep 2
done
echo "solution: phoenix-web did not log primary=ok storage=ok in time" >&2
exit 1

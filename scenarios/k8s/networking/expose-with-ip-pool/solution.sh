#!/usr/bin/env bash
# Reference solution for k8s/networking/expose-with-ip-pool. Used only by
# `sev validate`.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: v1
kind: Service
metadata:
  name: phoenix-edge
  namespace: ledger
  labels:
    expose: external
spec:
  type: LoadBalancer
  selector:
    app: phoenix-api
  ports:
    - name: http
      protocol: TCP
      port: 80
      targetPort: 8080
---
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: ledger-pool
spec:
  blocks:
    - cidr: "198.51.100.240/28"
  serviceSelector:
    matchLabels:
      expose: external
---
apiVersion: cilium.io/v2alpha1
kind: CiliumL2AnnouncementPolicy
metadata:
  name: ledger-l2
spec:
  serviceSelector:
    matchLabels:
      expose: external
  nodeSelector:
    matchLabels:
      role: edge
  interfaces:
    - ^eth0$
  loadBalancerIPs: true
EOF

# Wait for LB-IPAM assignment and L2 lease election on an edge node.
for _ in $(seq 1 30); do
  vip=$(kubectl --request-timeout=20s -n ledger get svc phoenix-edge -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
  holder=$(kubectl --request-timeout=20s -n kube-system get lease cilium-l2announce-ledger.phoenix-edge -o jsonpath='{.spec.holderIdentity}' 2>/dev/null || true)
  if [ -n "$vip" ] && [ -n "$holder" ]; then
    exit 0
  fi
  sleep 2
done
echo "solution: phoenix-edge did not receive a LoadBalancer IP and L2 announcement lease in time" >&2
exit 1

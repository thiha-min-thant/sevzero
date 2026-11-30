#!/usr/bin/env bash
# Reference fix for k8s/networking/default-deny-dns: allow the pods of the
# namespace to ask the cluster DNS, and nothing else. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-cluster-dns
  namespace: ledger
spec:
  podSelector: {}
  policyTypes:
    - Egress
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
EOF

for _ in $(seq 1 40); do
  if kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null | grep 'api=ok archive=blocked' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: phoenix-web did not recover" >&2
kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=5 >&2 || true
exit 1

#!/usr/bin/env bash
# Reference solution for k8s/security/block-node-metadata. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: deny-metadata-egress
  namespace: ledger
spec:
  podSelector:
    matchLabels:
      app: phoenix-web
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
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
            except:
              - 169.254.169.254/32
EOF

sleep 4
for _ in $(seq 1 40); do
  good=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=2 2>/dev/null | grep -c 'metadata=000 api=200$' || true)
  wren_ok=$(kubectl --request-timeout=20s -n wren logs deploy/wren-probe --tail=1 2>/dev/null | grep -c 'metadata=200$' || true)
  if [ "$good" -eq 2 ] && [ "$wren_ok" -eq 1 ]; then
    exit 0
  fi
  sleep 3
done
echo "solution: probes did not reach expected state" >&2
kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=3 >&2 || true
kubectl --request-timeout=20s -n wren logs deploy/wren-probe --tail=2 >&2 || true
exit 1

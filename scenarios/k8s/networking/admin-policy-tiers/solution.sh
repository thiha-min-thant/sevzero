#!/usr/bin/env bash
# Reference solution for k8s/networking/admin-policy-tiers. Used only by
# sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: policy.networking.k8s.io/v1alpha1
kind: AdminNetworkPolicy
metadata:
  name: platform-guard
spec:
  priority: 10
  subject:
    namespaces:
      matchExpressions:
        - key: kubernetes.io/metadata.name
          operator: In
          values:
            - ledger
            - gameday
  egress:
    - name: deny-wren-billing
      action: Deny
      to:
        - pods:
            namespaceSelector:
              matchLabels:
                kubernetes.io/metadata.name: wren
            podSelector:
              matchLabels:
                app: wren-billing
      ports:
        - portNumber:
            protocol: TCP
            port: 8080
    - name: pass-wren-status
      action: Pass
      to:
        - pods:
            namespaceSelector:
              matchLabels:
                kubernetes.io/metadata.name: wren
            podSelector:
              matchLabels:
                app: wren-status
      ports:
        - portNumber:
            protocol: TCP
            port: 8080
---
apiVersion: policy.networking.k8s.io/v1alpha1
kind: BaselineAdminNetworkPolicy
metadata:
  name: default
spec:
  subject:
    namespaces:
      matchExpressions:
        - key: kubernetes.io/metadata.name
          operator: In
          values:
            - ledger
            - gameday
  egress:
    - name: deny-wren-baseline
      action: Deny
      to:
        - namespaces:
            matchLabels:
              kubernetes.io/metadata.name: wren
      ports:
        - portNumber:
            protocol: TCP
            port: 8080
EOF

sleep 4
for _ in $(seq 1 40); do
  ops_ok=$(kubectl --request-timeout=20s -n wren logs deploy/wren-ops --tail=2 2>/dev/null | grep -c 'billing=open status=open$' || true)
  web_ok=$(kubectl --request-timeout=20s -n ledger logs deploy/phoenix-web --tail=2 2>/dev/null | grep -c 'api=ok billing=blocked status=open$' || true)
  drill_ok=$(kubectl --request-timeout=20s -n gameday logs deploy/phoenix-drill --tail=2 2>/dev/null | grep -c 'api=ok billing=blocked status=blocked$' || true)
  if [ "$ops_ok" -eq 2 ] && [ "$web_ok" -eq 2 ] && [ "$drill_ok" -eq 2 ]; then
    exit 0
  fi
  sleep 3
done
ops=$(kubectl --request-timeout=20s -n wren logs deploy/wren-ops --tail=2 2>/dev/null || true)
web=$(kubectl --request-timeout=20s -n ledger logs deploy/phoenix-web --tail=2 2>/dev/null || true)
drill=$(kubectl --request-timeout=20s -n gameday logs deploy/phoenix-drill --tail=2 2>/dev/null || true)
echo "solution: callers did not reach expected state (ops: $ops; web: $web; drill: $drill)" >&2
kubectl --request-timeout=20s describe adminnetworkpolicy platform-guard >&2 || true
kubectl --request-timeout=20s describe baselineadminnetworkpolicy default >&2 || true
exit 1

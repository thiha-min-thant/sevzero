#!/usr/bin/env bash
# Reference solution for k8s/networking/clusterwide-policy-tier. Used only by
# sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumClusterwideNetworkPolicy
metadata:
  name: wren-control-deny
spec:
  endpointSelector:
    matchExpressions:
      - key: io.kubernetes.pod.namespace
        operator: In
        values:
          - ledger
          - gameday
  egressDeny:
    - toEndpoints:
        - matchLabels:
            io.kubernetes.pod.namespace: wren
            app: wren-control
      toPorts:
        - ports:
            - port: "8080"
              protocol: TCP
EOF

sleep 4
for _ in $(seq 1 40); do
  ops_ok=$(kubectl --request-timeout=20s -n wren logs deploy/wren-ops --tail=2 2>/dev/null | grep -c 'control=open$' || true)
  web_ok=$(kubectl --request-timeout=20s -n ledger logs deploy/phoenix-web --tail=2 2>/dev/null | grep -c 'api=ok control=blocked$' || true)
  drill_ok=$(kubectl --request-timeout=20s -n gameday logs deploy/phoenix-drill --tail=2 2>/dev/null | grep -c 'control=blocked$' || true)
  if [ "$ops_ok" -eq 2 ] && [ "$web_ok" -eq 2 ] && [ "$drill_ok" -eq 2 ]; then
    exit 0
  fi
  sleep 3
done
ops=$(kubectl --request-timeout=20s -n wren logs deploy/wren-ops --tail=2 2>/dev/null || true)
web=$(kubectl --request-timeout=20s -n ledger logs deploy/phoenix-web --tail=2 2>/dev/null || true)
drill=$(kubectl --request-timeout=20s -n gameday logs deploy/phoenix-drill --tail=2 2>/dev/null || true)
echo "solution: callers did not reach expected state (ops: $ops; web: $web; drill: $drill)" >&2
kubectl --request-timeout=20s describe ciliumclusterwidenetworkpolicy wren-control-deny >&2 || true
exit 1

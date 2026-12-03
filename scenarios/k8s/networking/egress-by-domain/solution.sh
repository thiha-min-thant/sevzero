#!/usr/bin/env bash
# Reference solution for k8s/networking/egress-by-domain. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: reporter-egress
  namespace: ledger
spec:
  endpointSelector:
    matchLabels:
      app: phoenix-reporter
  egress:
    - toEndpoints:
        - matchLabels:
            io.kubernetes.pod.namespace: kube-system
            k8s-app: kube-dns
      toPorts:
        - ports:
            - port: "53"
              protocol: ANY
          rules:
            dns:
              - matchPattern: "*"
    - toFQDNs:
        - matchPattern: "*.feeds.partner.internal"
      toPorts:
        - ports:
            - port: "8080"
              protocol: TCP
EOF

for _ in $(seq 1 35); do
  rep_lines=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-reporter --tail=2 2>/dev/null || true)
  rep_good=$(printf '%s\n' "$rep_lines" | grep -c 'rates8080=200 quotes8080=200 rates9090=000 admin=000 vendor=000$' || true)
  web_last=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)
  if [ "$rep_good" -eq 2 ]; then
    case "$web_last" in
      *'vendor=200') exit 0 ;;
    esac
  fi
  sleep 3
done
echo "solution: callers did not observe the expected egress policy" >&2
kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-reporter --tail=3 >&2 || true
kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=2 >&2 || true
kubectl --request-timeout=20s -n "$NS" describe ciliumnetworkpolicy reporter-egress >&2 || true
exit 1

#!/usr/bin/env bash
# Reference solution for k8s/networking/archive-ingress. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: archive-ingress
  namespace: ledger-db
spec:
  podSelector:
    matchLabels:
      app: phoenix-archive
  policyTypes:
    - Ingress
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: ledger
          podSelector:
            matchLabels:
              app: phoenix-web
      ports:
        - protocol: TCP
          port: 8080
EOF

state_of() { kubectl --request-timeout=20s -n "$1" logs "deploy/$2" --tail=1 2>/dev/null || true; }
for _ in $(seq 1 30); do
  case "$(state_of ledger phoenix-web)|$(state_of ledger phoenix-reporter)|$(state_of ledger-db wren-probe)" in
    *archive=open*'|'*archive=blocked*'|'*archive=blocked*) exit 0 ;;
  esac
  sleep 3
done
echo "solution: the callers do not see the policy" >&2
exit 1

#!/usr/bin/env bash
# Reference solution for k8s/networking/pod-cidr-split. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

worker2_cidr=$(kubectl --request-timeout=20s get nodes -o jsonpath='{range .items[*]}{.metadata.name}|{.spec.podCIDR}{"\n"}{end}' \
  | awk -F'|' '$1 ~ /-worker2$/ { print $2; exit }')
if [ -z "$worker2_cidr" ]; then
  echo "solution: could not determine -worker2 PodCIDR" >&2
  exit 1
fi

kubectl --request-timeout=60s apply -f - <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: archive-cidr
  namespace: ledger
spec:
  podSelector:
    matchLabels:
      app: phoenix-archive
  policyTypes:
    - Ingress
  ingress:
    - from:
        - ipBlock:
            cidr: 10.250.0.0/16
            except:
              - $worker2_cidr
      ports:
        - protocol: TCP
          port: 8080
EOF

sleep 5
weba=""
webb=""
for _ in $(seq 1 40); do
  weba_open=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web-a --tail=2 2>/dev/null | grep -c 'archive=open$' || true)
  webb_blocked=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web-b --tail=2 2>/dev/null | grep -c 'archive=blocked$' || true)
  if [ "$weba_open" -eq 2 ] && [ "$webb_blocked" -eq 2 ]; then
    exit 0
  fi
  sleep 3
done
weba=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web-a --tail=2 2>/dev/null || true)
webb=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web-b --tail=2 2>/dev/null || true)
echo "solution: callers did not reach expected state (web-a: $weba; web-b: $webb)" >&2
kubectl --request-timeout=20s -n "$NS" describe networkpolicy archive-cidr >&2 || true
exit 1

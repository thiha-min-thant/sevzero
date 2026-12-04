#!/usr/bin/env bash
# Reference solution for k8s/networking/spire-mutual-auth. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: api-spire-auth
  namespace: ledger
spec:
  endpointSelector:
    matchLabels:
      app: phoenix-api
  ingress:
    - fromEndpoints:
        - matchLabels:
            app: phoenix-web
      authentication:
        mode: required
      toPorts:
        - ports:
            - port: "8080"
              protocol: TCP
EOF

api_id=$(kubectl --request-timeout=20s -n "$NS" get ciliumendpoints -l app=phoenix-api -o jsonpath='{.items[0].status.identity.id}' 2>/dev/null || true)
web_id=$(kubectl --request-timeout=20s -n "$NS" get ciliumendpoints -l app=phoenix-web -o jsonpath='{.items[0].status.identity.id}' 2>/dev/null || true)

for _ in $(seq 1 30); do
  web=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=2 2>/dev/null || true)
  probe=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-probe --tail=2 2>/dev/null || true)
  auth=$(kubectl --request-timeout=20s -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf auth list 2>/dev/null || true)
  web_ok=$(printf '%s\n' "$web" | grep -c ' api=200$' || true)
  probe_ok=$(printf '%s\n' "$probe" | grep -c ' api=000$' || true)
  auth_ok=$(printf '%s\n' "$auth" | awk -v api="$api_id" -v web="$web_id" '
    $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $4 == "spire" && (($1 == api && $2 == web) || ($1 == web && $2 == api)) { found = 1 }
    END { print found + 0 }
  ')
  if [ "$web_ok" = "2" ] && [ "$probe_ok" = "2" ] && [ "$auth_ok" = "1" ]; then
    exit 0
  fi
  sleep 2
done

echo "solution: SPIRE mutual authentication did not converge (web: $web; probe: $probe; auth: $auth)" >&2
kubectl --request-timeout=20s -n "$NS" describe ciliumnetworkpolicy api-spire-auth >&2 || true
exit 1

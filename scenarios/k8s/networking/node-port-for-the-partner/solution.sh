#!/usr/bin/env bash
# Reference solution for k8s/networking/node-port-for-the-partner. Used only
# by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: v1
kind: Service
metadata:
  name: phoenix-api-partner
  namespace: ledger
spec:
  type: NodePort
  selector:
    app: phoenix-api
  ports:
    - name: http
      protocol: TCP
      port: 8080
      targetPort: 8080
      nodePort: 30080
EOF

for _ in $(seq 1 20); do
  if kubectl --request-timeout=20s -n "$NS" logs deploy/wren-probe --tail=1 2>/dev/null | grep 'ok: node port 30080 answered by phoenix-api-' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: the node port does not answer" >&2
kubectl --request-timeout=20s -n "$NS" logs deploy/wren-probe --tail=3 >&2 || true
kubectl --request-timeout=20s -n "$NS" get svc,endpointslices,pods -o wide >&2 || true
exit 1

#!/usr/bin/env bash
# Reference solution for k8s/networking/service-for-the-api. Used only by sev
# validate; it waits until the caller has resolved the new name.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: v1
kind: Service
metadata:
  name: phoenix-api
  namespace: ledger
spec:
  type: ClusterIP
  selector:
    app: phoenix
    role: api
  sessionAffinity: ClientIP
  sessionAffinityConfig:
    clientIP:
      timeoutSeconds: 600
  ports:
    - name: http
      port: 80
      targetPort: http
EOF

# The name was looked up, and found missing, a second ago: the DNS cache
# keeps that answer for up to thirty seconds.
for _ in $(seq 1 50); do
  answered=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=8 2>/dev/null | grep -c 'ok: answered by phoenix-api-' || true)
  if [ "$answered" = "8" ]; then
    exit 0
  fi
  sleep 3
done
echo "solution: phoenix-web never got eight answers in a row" >&2
exit 1

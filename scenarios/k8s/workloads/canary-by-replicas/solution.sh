#!/usr/bin/env bash
# Reference solution for k8s/workloads/canary-by-replicas: a second
# Deployment whose pods the existing Service selects. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: phoenix-api-canary
  namespace: ledger
  labels:
    app: phoenix-api
    track: canary
spec:
  replicas: 1
  selector:
    matchLabels:
      app: phoenix-api
      track: canary
  template:
    metadata:
      labels:
        app: phoenix-api
        track: canary
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: server
          image: registry.k8s.io/e2e-test-images/agnhost:2.57
          args: ["netexec", "--http-port=8080"]
          ports:
            - name: http
              containerPort: 8080
          readinessProbe:
            httpGet:
              path: /healthz
              port: 8080
            periodSeconds: 5
          resources:
            requests:
              cpu: 10m
              memory: 32Mi
            limits:
              cpu: 200m
              memory: 128Mi
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
EOF
kubectl -n "$NS" rollout status deploy/phoenix-api-canary --timeout=120s

for _ in $(seq 1 30); do
  if kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=60 2>/dev/null | grep 'ok: answered by phoenix-api-canary-' >/dev/null; then
    exit 0
  fi
  sleep 2
done
echo "solution: phoenix-web was never answered by the canary" >&2
exit 1

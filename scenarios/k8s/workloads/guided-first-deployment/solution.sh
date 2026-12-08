#!/usr/bin/env bash
# Reference solution for k8s/workloads/guided-first-deployment.
# Runs on the host with kubectl only, written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

NS=ledger
k() { kubectl --request-timeout=60s "$@"; }

# Step 1: create phoenix-api Deployment.
k apply -f - >/dev/null <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: phoenix-api
  namespace: ledger
  labels:
    app: phoenix-api
spec:
  replicas: 1
  selector:
    matchLabels:
      app: phoenix-api
  template:
    metadata:
      labels:
        app: phoenix-api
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
k -n "$NS" rollout status deploy/phoenix-api --timeout=120s >/dev/null

# Step 2: expose phoenix-api via ClusterIP Service.
k -n "$NS" expose deploy/phoenix-api --name=phoenix-api --port=8080 --target-port=8080 --type=ClusterIP >/dev/null

# Step 3: scale phoenix-api to 2 ready replicas.
k -n "$NS" scale deploy/phoenix-api --replicas=2 >/dev/null
k -n "$NS" rollout status deploy/phoenix-api --timeout=120s >/dev/null

# Wait for CoreDNS negative cache to expire and phoenix-web to observe 200s.
i=0
while [ "$i" -lt 20 ]; do
  if k -n "$NS" logs deploy/phoenix-web --tail=5 2>/dev/null | grep 'ok: phoenix-api answered' >/dev/null; then
    exit 0
  fi
  sleep 3
  i=$((i + 1))
done

echo "solution: phoenix-web never logged a 200 from phoenix-api" >&2
exit 1

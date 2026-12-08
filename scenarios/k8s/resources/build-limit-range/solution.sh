#!/usr/bin/env bash
# Reference solution for k8s/resources/build-limit-range: create the LimitRange
# and ResourceQuota first, then deploy a 2-replica ledger-worker with no
# explicit container resources so defaults are injected at admission time.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

NS=ledger
k() { kubectl --request-timeout=20s "$@"; }

k apply -f - <<'EOF'
apiVersion: v1
kind: LimitRange
metadata:
  name: ledger-defaults
  namespace: ledger
spec:
  limits:
    - type: Container
      default:
        cpu: 200m
        memory: 128Mi
      defaultRequest:
        cpu: 100m
        memory: 64Mi
---
apiVersion: v1
kind: ResourceQuota
metadata:
  name: ledger-quota
  namespace: ledger
spec:
  hard:
    pods: "4"
    limits.cpu: "1"
    limits.memory: "512Mi"
EOF

k apply -f - <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ledger-worker
  namespace: ledger
  labels:
    app: ledger-worker
spec:
  replicas: 2
  selector:
    matchLabels:
      app: ledger-worker
  template:
    metadata:
      labels:
        app: ledger-worker
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: worker
          image: registry.k8s.io/e2e-test-images/agnhost:2.57
          args: ["pause"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
EOF

k -n "$NS" rollout status deploy/ledger-worker --timeout=120s

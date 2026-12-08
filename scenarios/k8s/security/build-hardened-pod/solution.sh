#!/usr/bin/env bash
# Reference solution for k8s/security/build-hardened-pod. Used only by sev
# validate. Written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ledger-vault
  namespace: ledger
  labels:
    app: ledger-vault
spec:
  replicas: 1
  selector:
    matchLabels:
      app: ledger-vault
  template:
    metadata:
      labels:
        app: ledger-vault
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 10001
        runAsGroup: 10001
        seccompProfile:
          type: RuntimeDefault
      volumes:
        - name: tmp
          emptyDir: {}
      containers:
        - name: vault
          image: quay.io/curl/curl:8.22.0@sha256:58adaa4e8dca9c988bae2aba4ab3434a0bb2da16bbe3f92dec39ec7785166777
          command:
            - /bin/sh
            - -c
            - |
              trap 'exit 0' TERM
              while true; do
                date -u +%FT%TZ > /tmp/ready
                sleep 5
              done
          securityContext:
            runAsNonRoot: true
            runAsUser: 10001
            readOnlyRootFilesystem: true
            allowPrivilegeEscalation: false
            capabilities:
              drop:
                - ALL
            seccompProfile:
              type: RuntimeDefault
          volumeMounts:
            - name: tmp
              mountPath: /tmp
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
            limits:
              cpu: 100m
              memory: 64Mi
EOF

kubectl -n "$NS" rollout status deploy/ledger-vault --timeout=120s

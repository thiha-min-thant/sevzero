#!/usr/bin/env bash
# Reference solution for k8s/rbac/build-least-privilege-role. Used only by sev
# validate. Written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger
k() { kubectl --request-timeout=60s -n "$NS" "$@"; }

k create serviceaccount config-reader --dry-run=client -o yaml | kubectl --request-timeout=60s apply -f -
k create role config-reader --verb=get,list --resource=configmaps --dry-run=client -o yaml | kubectl --request-timeout=60s apply -f -
k create rolebinding config-reader --role=config-reader --serviceaccount="$NS:config-reader" --dry-run=client -o yaml | kubectl --request-timeout=60s apply -f -

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: config-watcher
  namespace: ledger
  labels:
    app: config-watcher
spec:
  replicas: 1
  selector:
    matchLabels:
      app: config-watcher
  template:
    metadata:
      labels:
        app: config-watcher
    spec:
      serviceAccountName: config-reader
      automountServiceAccountToken: true
      containers:
        - name: watcher
          image: quay.io/curl/curl:8.22.0@sha256:58adaa4e8dca9c988bae2aba4ab3434a0bb2da16bbe3f92dec39ec7785166777
          command:
            - /bin/sh
            - -c
            - |
              trap 'exit 0' TERM
              while true; do
                sleep 10
              done
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
            limits:
              cpu: 100m
              memory: 64Mi
EOF

kubectl -n "$NS" rollout status deploy/config-watcher --timeout=120s

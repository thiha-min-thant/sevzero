#!/usr/bin/env bash
set -euo pipefail

export KUBECONFIG=/etc/rancher/k3s/k3s.yaml

apparmor_parser -r /etc/apparmor.d/ledger-deny-write

kubectl -n ledger delete pod phoenix-writer --ignore-not-found --wait=true >/dev/null

kubectl apply -f - >/dev/null <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: phoenix-writer
  namespace: ledger
  labels:
    app: phoenix-writer
spec:
  securityContext:
    appArmorProfile:
      type: Localhost
      localhostProfile: ledger-deny-write
  containers:
    - name: writer
      image: busybox:1.37
      command: ["sh", "-c", "sleep 3600"]
EOF

kubectl -n ledger wait --for=condition=Ready pod/phoenix-writer --timeout=90s >/dev/null

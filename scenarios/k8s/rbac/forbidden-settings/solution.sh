#!/usr/bin/env bash
# Reference fix: point the existing Role at the ConfigMap that exists.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl -n ledger patch role ledger-settings-reader --type=json \
  -p='[{"op": "replace", "path": "/rules/0/resourceNames", "value": ["ledger-settings"]}]'

kubectl -n ledger wait --for=condition=Ready pod -l app=phoenix-api --timeout=120s

#!/usr/bin/env bash
# Reference solution for k8s/config/key-as-a-file. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

# 288 is 0440: a JSON patch has no octal numbers.
kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-signer --type=strategic -p '{
  "spec": {"template": {"spec": {
    "volumes": [{"name": "signing-key", "secret": {
      "secretName": "phoenix-signing",
      "defaultMode": 288,
      "items": [{"key": "signing.key", "path": "signing.key"}]
    }}],
    "containers": [{
      "name": "signer",
      "volumeMounts": [{"name": "signing-key", "mountPath": "/etc/phoenix/keys", "readOnly": true}]
    }]
  }}}
}'
kubectl -n "$NS" rollout status deploy/phoenix-signer --timeout=120s

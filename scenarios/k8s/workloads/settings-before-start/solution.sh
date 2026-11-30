#!/usr/bin/env bash
# Reference solution for k8s/workloads/settings-before-start. Used only by
# sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-api --type=strategic -p '{
  "spec": {"template": {"spec": {
    "volumes": [{"name": "settings", "emptyDir": {}}],
    "initContainers": [{
      "name": "render-settings",
      "image": "quay.io/curl/curl:8.22.0",
      "command": ["sh", "-c", "echo mode=ledger > /etc/phoenix/settings.conf"],
      "securityContext": {"allowPrivilegeEscalation": false, "readOnlyRootFilesystem": true, "capabilities": {"drop": ["ALL"]}},
      "volumeMounts": [{"name": "settings", "mountPath": "/etc/phoenix"}]
    }],
    "containers": [{
      "name": "api",
      "volumeMounts": [{"name": "settings", "mountPath": "/etc/phoenix", "readOnly": true}]
    }]
  }}}
}'
kubectl -n "$NS" rollout status deploy/phoenix-api --timeout=120s

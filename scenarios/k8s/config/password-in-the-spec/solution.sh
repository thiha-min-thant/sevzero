#!/usr/bin/env bash
# Reference solution for k8s/config/password-in-the-spec: read the value
# where it is, store it in a Secret, point the env entry at the Secret. Used
# only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger
k() { kubectl --request-timeout=60s "$@"; }

password=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="DB_PASSWORD")].value}')
[ -n "$password" ] || { echo "solution: the template has no DB_PASSWORD value" >&2; exit 1; }
k -n "$NS" create secret generic phoenix-db --from-literal=password="$password"
# DB_PASSWORD is the container's only env entry, so it is at index 0.
k -n "$NS" patch deploy phoenix-api --type=json -p '[
  {"op": "replace", "path": "/spec/template/spec/containers/0/env/0", "value": {
    "name": "DB_PASSWORD",
    "valueFrom": {"secretKeyRef": {"name": "phoenix-db", "key": "password"}}
  }}
]'
kubectl -n "$NS" rollout status deploy/phoenix-api --timeout=120s

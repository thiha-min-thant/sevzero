#!/usr/bin/env bash
# Reference solution for k8s/workloads/log-to-stdout: a second container that
# tails the file from the shared volume. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-api --type=json -p '[
  {"op": "add", "path": "/spec/template/spec/containers/-", "value": {
    "name": "log-tail",
    "image": "quay.io/curl/curl:8.22.0",
    "command": ["tail", "-n", "+1", "-F", "/var/log/phoenix/access.log"],
    "resources": {"requests": {"cpu": "10m", "memory": "16Mi"}, "limits": {"cpu": "100m", "memory": "64Mi"}},
    "securityContext": {"allowPrivilegeEscalation": false, "readOnlyRootFilesystem": true, "capabilities": {"drop": ["ALL"]}},
    "volumeMounts": [{"name": "logs", "mountPath": "/var/log/phoenix", "readOnly": true}]
  }}
]'
kubectl -n "$NS" rollout status deploy/phoenix-api --timeout=120s

for _ in $(seq 1 20); do
  if kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-api -c log-tail --tail=1 2>/dev/null | grep 'seq=' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: log-tail never printed the access log" >&2
exit 1

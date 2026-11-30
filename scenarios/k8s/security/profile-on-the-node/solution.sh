#!/usr/bin/env bash
# Reference solution for k8s/security/profile-on-the-node. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-importer --type=json -p='[
  {"op": "replace", "path": "/spec/template/spec/securityContext/seccompProfile",
   "value": {"type": "Localhost", "localhostProfile": "ledger/no-chmod.json"}}
]'
kubectl -n "$NS" rollout status deploy/phoenix-importer --timeout=150s
for _ in $(seq 1 20); do
  if kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-importer --tail=1 2>/dev/null | grep 'phoenix-importer: chmod refused' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: the importer is not refused the chmod" >&2
kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-importer --tail=3 >&2 || true
kubectl --request-timeout=20s -n "$NS" describe pod -l app=phoenix-importer >&2 || true
exit 1

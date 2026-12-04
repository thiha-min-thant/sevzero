#!/usr/bin/env bash
# Reference solution for k8s/security/reduce-host-footprint. Used only by sev
# validate. Strips host namespaces, privileged mode, hostPath mount and token
# automounting from Deployment phoenix-agent in place while preserving its
# image, command and port 8080 availability.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-agent --type=json -p '[
  {"op": "replace", "path": "/spec/template/spec/hostNetwork", "value": false},
  {"op": "replace", "path": "/spec/template/spec/hostPID", "value": false},
  {"op": "replace", "path": "/spec/template/spec/hostIPC", "value": false},
  {"op": "replace", "path": "/spec/template/spec/dnsPolicy", "value": "ClusterFirst"},
  {"op": "replace", "path": "/spec/template/spec/automountServiceAccountToken", "value": false},
  {"op": "add", "path": "/spec/template/spec/securityContext", "value": {
    "runAsNonRoot": true,
    "runAsUser": 10001,
    "runAsGroup": 10001,
    "seccompProfile": {"type": "RuntimeDefault"}
  }},
  {"op": "replace", "path": "/spec/template/spec/volumes", "value": [
    {"name": "scratch", "emptyDir": {}}
  ]},
  {"op": "replace", "path": "/spec/template/spec/containers/0/securityContext", "value": {
    "privileged": false,
    "runAsNonRoot": true,
    "runAsUser": 10001,
    "runAsGroup": 10001,
    "allowPrivilegeEscalation": false,
    "readOnlyRootFilesystem": true,
    "capabilities": {"drop": ["ALL"]}
  }},
  {"op": "replace", "path": "/spec/template/spec/containers/0/volumeMounts", "value": [
    {"name": "scratch", "mountPath": "/var/run/phoenix"}
  ]}
]'

kubectl -n "$NS" rollout status deploy/phoenix-agent --timeout=120s

pod=$(kubectl --request-timeout=20s -n "$NS" get pods -l app=phoenix-agent -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"\n"}{end}' | grep '^|' | cut -d'|' -f2)
for _ in $(seq 1 20); do
  if kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web -c web --tail=3 2>/dev/null | grep " ok ${pod}\$" >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: phoenix-web is not receiving ok responses from $pod" >&2
kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web -c web --tail=5 >&2 || true
exit 1

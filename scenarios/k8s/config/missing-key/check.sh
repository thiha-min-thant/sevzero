#!/usr/bin/env bash
# Grades k8s/config/missing-key. Exit 0 pass, 1 fail.
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# ($k and $v are Go template variables, not shell ones.)
# shellcheck disable=SC2016
keys=$(kubectl -n "$NS" get configmap ledger-config -o go-template='{{range $k, $v := .data}}{{$k}} {{end}}' 2>/dev/null)
if [ "$keys" != "log_level region " ]; then
  say_fail "ConfigMap ledger-config was changed (keys: ${keys:-none}); it is the platform team's, fix the Deployment"
fi

ref_name=$(kubectl -n "$NS" get deploy phoenix-api -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="LOG_LEVEL")].valueFrom.configMapKeyRef.name}' 2>/dev/null)
optional=$(kubectl -n "$NS" get deploy phoenix-api -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="LOG_LEVEL")].valueFrom.configMapKeyRef.optional}' 2>/dev/null)
if [ "$ref_name" != "ledger-config" ]; then
  say_fail "LOG_LEVEL must come from the ConfigMap ledger-config, not from a literal value"
fi
if [ "$optional" = "true" ]; then
  say_fail "the ConfigMap reference was made optional; the setting is required"
fi

ready=""
for _ in $(seq 1 10); do
  ready=$(kubectl -n "$NS" get pods -l app=phoenix-api -o jsonpath='{.items[*].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
  if printf '%s' "$ready" | grep True >/dev/null; then
    break
  fi
  sleep 2
done
if ! printf '%s' "$ready" | grep True >/dev/null; then
  say_fail "the phoenix-api pod is still not running"
elif ! kubectl -n "$NS" logs deploy/phoenix-api --tail=1 2>/dev/null | grep 'LOG_LEVEL=info' >/dev/null; then
  say_fail "LOG_LEVEL inside the container is not the ConfigMap's value"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-api runs with LOG_LEVEL from the untouched ConfigMap"

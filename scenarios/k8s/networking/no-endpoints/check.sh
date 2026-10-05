#!/usr/bin/env bash
# Grades k8s/networking/no-endpoints. Exit 0 pass, 1 fail.
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

label=$(kubectl -n "$NS" get deploy ledger-api -o jsonpath='{.spec.template.metadata.labels.app}' 2>/dev/null)
if [ "$label" != "ledger-api" ]; then
  say_fail "the ledger-api pod labels were changed (app=${label:-unset}); fix the Service instead"
fi
selector=$(kubectl -n "$NS" get svc ledger-api -o jsonpath='{.spec.selector}' 2>/dev/null)
svc_type=$(kubectl -n "$NS" get svc ledger-api -o jsonpath='{.spec.type}' 2>/dev/null)
if [ -z "$selector" ] || [ "$svc_type" != "ClusterIP" ]; then
  say_fail "Service ledger-api must stay a ClusterIP Service that selects pods"
fi

addresses=$(kubectl -n "$NS" get endpointslices -l kubernetes.io/service-name=ledger-api -o jsonpath='{.items[*].endpoints[?(@.conditions.ready==true)].addresses[*]}' 2>/dev/null)
if [ -z "$addresses" ]; then
  say_fail "Service ledger-api still has no ready endpoints"
fi

ok=0
for _ in $(seq 1 10); do
  if kubectl -n "$NS" logs deploy/ledger-web --tail=1 2>/dev/null | grep -q 'ok: ledger-api answered'; then
    ok=1
    break
  fi
  sleep 3
done
if [ "$ok" -ne 1 ]; then
  say_fail "ledger-web still cannot reach ledger-api through the Service"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the ledger-api Service selects its pod and ledger-web gets answers"

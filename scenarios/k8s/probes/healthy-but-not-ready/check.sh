#!/usr/bin/env bash
# Grades k8s/probes/healthy-but-not-ready. Exit 0 pass, 1 fail.
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

path=$(kubectl -n "$NS" get deploy phoenix-web -o jsonpath='{.spec.template.spec.containers[0].readinessProbe.httpGet.path}' 2>/dev/null)
if [ -z "$path" ]; then
  say_fail "phoenix-web has no HTTP readiness probe any more; the probe has to stay"
else
  probe_port=$(kubectl -n "$NS" get deploy phoenix-web -o jsonpath='{.spec.template.spec.containers[0].readinessProbe.httpGet.port}')
  svc_port=$(kubectl -n "$NS" get svc phoenix-web -o jsonpath='{.spec.ports[0].targetPort}')
  if [ "$probe_port" != "$svc_port" ]; then
    say_fail "the readiness probe and the Service do not agree on which container port to use"
  fi
fi

ready=""
for _ in $(seq 1 10); do
  ready=$(kubectl -n "$NS" get pods -l app=phoenix-web -o jsonpath='{.items[*].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
  if printf '%s' "$ready" | grep True >/dev/null; then
    break
  fi
  sleep 2
done
if ! printf '%s' "$ready" | grep True >/dev/null; then
  say_fail "phoenix-web pods are still not Ready"
fi

addresses=$(kubectl -n "$NS" get endpointslices -l kubernetes.io/service-name=phoenix-web -o jsonpath='{.items[*].endpoints[?(@.conditions.ready==true)].addresses[*]}' 2>/dev/null)
if [ -z "$addresses" ]; then
  say_fail "Service phoenix-web has no ready endpoints"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-web is Ready and its Service has endpoints"

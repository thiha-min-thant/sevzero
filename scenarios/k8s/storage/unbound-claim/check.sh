#!/usr/bin/env bash
# Grades k8s/storage/unbound-claim. Exit 0 pass, 1 fail.
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

claim=$(kubectl -n "$NS" get deploy phoenix-store -o jsonpath='{.spec.template.spec.volumes[?(@.name=="data")].persistentVolumeClaim.claimName}' 2>/dev/null)
if [ "$claim" != "ledger-data" ]; then
  say_fail "phoenix-store no longer mounts the PersistentVolumeClaim ledger-data"
fi

pvc_phase=$(kubectl -n "$NS" get pvc ledger-data -o jsonpath='{.status.phase}' 2>/dev/null)
if [ "$pvc_phase" != "Bound" ]; then
  say_fail "PersistentVolumeClaim ledger-data is ${pvc_phase:-missing}, not Bound"
fi

ready=""
for _ in $(seq 1 10); do
  ready=$(kubectl -n "$NS" get pods -l app=phoenix-store -o jsonpath='{.items[*].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
  if printf '%s' "$ready" | grep True >/dev/null; then
    break
  fi
  sleep 2
done
if ! printf '%s' "$ready" | grep True >/dev/null; then
  say_fail "the phoenix-store pod is still not Ready"
elif ! kubectl -n "$NS" logs deploy/phoenix-store --tail=3 2>/dev/null | grep 'heartbeat written' >/dev/null; then
  say_fail "phoenix-store is running but not writing to its volume"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: ledger-data is Bound and phoenix-store writes to it"

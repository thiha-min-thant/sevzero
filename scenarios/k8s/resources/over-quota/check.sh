#!/usr/bin/env bash
# Grades k8s/resources/over-quota. Exit 0 pass, 1 fail.
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

req_mem=$(kubectl -n "$NS" get resourcequota ledger-compute -o jsonpath='{.spec.hard.requests\.memory}' 2>/dev/null)
lim_mem=$(kubectl -n "$NS" get resourcequota ledger-compute -o jsonpath='{.spec.hard.limits\.memory}' 2>/dev/null)
pods=$(kubectl -n "$NS" get resourcequota ledger-compute -o jsonpath='{.spec.hard.pods}' 2>/dev/null)
if [ "$req_mem" != "1Gi" ] || [ "$lim_mem" != "2Gi" ] || [ "$pods" != "10" ]; then
  say_fail "the namespace quota was changed or removed; it is not yours to change"
fi

replicas=$(kubectl -n "$NS" get deploy phoenix-batch -o jsonpath='{.spec.replicas}' 2>/dev/null)
if [ "${replicas:-0}" -lt 1 ]; then
  say_fail "phoenix-batch was scaled to zero; it has to run"
fi

available=""
for _ in $(seq 1 10); do
  available=$(kubectl -n "$NS" get deploy phoenix-batch -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  if [ "${available:-0}" -ge 1 ]; then
    break
  fi
  sleep 2
done
if [ "${available:-0}" -lt 1 ]; then
  say_fail "phoenix-batch still has no available pod"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-batch runs within the namespace quota"

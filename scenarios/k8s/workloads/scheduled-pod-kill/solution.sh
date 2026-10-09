#!/usr/bin/env bash
# Reference fix: delete the game-day Schedule through Chaos Mesh's own API. Its
# PodChaos children carry a controller ownerReference, so the garbage collector
# removes them and the controller clears their finalizer within seconds. Then
# confirm that the phoenix-api pods stay put. Chaos Mesh itself is left alone.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
k() { kubectl --request-timeout=20s "$@"; }

kubectl -n gameday delete schedule gameday-api-kill --timeout=30s

# The children go with the Schedule; give the controller up to 40 s to clear
# their finalizers.
left=""
for _ in $(seq 1 20); do
  left=$(k -n gameday get podchaos -o name 2>/dev/null || true)
  if [ -z "$left" ]; then
    break
  fi
  sleep 2
done
if [ -n "$left" ]; then
  echo "solution: PodChaos children are still present in gameday: $left" >&2
  k -n gameday get podchaos >&2 || true
  exit 1
fi

# 45 s of unchanged phoenix-api pod UIDs, then all Ready.
snapshot() {
  k -n ledger get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.metadata.uid}{"\n"}{end}' 2>/dev/null | sort | tr '\n' ' '
}
before=$(snapshot || true)
sleep 45
after=$(snapshot || true)
if [ -z "$before" ] || [ "$before" != "$after" ]; then
  echo "solution: phoenix-api pods were still replaced after the Schedule was deleted" >&2
  k -n ledger get pods >&2 || true
  k get schedule,podchaos -A >&2 || true
  exit 1
fi
kubectl -n ledger wait --for=condition=Ready pod -l app=phoenix-api --timeout=30s

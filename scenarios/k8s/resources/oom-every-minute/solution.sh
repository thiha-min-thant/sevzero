#!/usr/bin/env bash
# Reference fix: delete the game-day Schedule through Chaos Mesh's own API. Its
# StressChaos children carry a controller ownerReference, so the garbage
# collector removes them and the controller clears their finalizer within
# seconds. Then wait for the phoenix-api container to come back from its
# backoff and run a minute without a restart. Chaos Mesh is left alone.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
k() { kubectl --request-timeout=20s "$@"; }

kubectl -n gameday delete schedule gameday-api-squeeze --timeout=30s

left=""
for _ in $(seq 1 20); do
  left=$(k -n gameday get stresschaos -o name 2>/dev/null || true)
  if [ -z "$left" ]; then
    break
  fi
  sleep 2
done
if [ -n "$left" ]; then
  echo "solution: StressChaos children are still present in gameday: $left" >&2
  k -n gameday get stresschaos >&2 || true
  exit 1
fi

# CrashLoopBackOff can hold the container for up to 80 s; then 60 s with the
# same restart count.
kubectl -n ledger wait --for=condition=Ready pod -l app=phoenix-api --timeout=120s >/dev/null
restarts() {
  k -n ledger get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.metadata.uid}/{.status.containerStatuses[0].restartCount}{"\n"}{end}' 2>/dev/null | sort | tr '\n' ' '
}
before=$(restarts || true)
sleep 60
after=$(restarts || true)
if [ -z "$before" ] || [ "$before" != "$after" ]; then
  echo "solution: phoenix-api still restarted after the Schedule was deleted (before: $before; after: $after)" >&2
  k -n ledger get pods >&2 || true
  k get schedule,stresschaos -A >&2 || true
  exit 1
fi

#!/usr/bin/env bash
# Reference solution for k8s/observability/top-memory-consumer. Used only by
# sev validate. Uses kubectl top pods --sort-by=memory to find the runaway
# cache pod, resolves its Deployment from its app label, scales only that
# Deployment to 0, and waits for both pod termination and fresh top metrics.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

top_pod=$(kubectl --request-timeout=30s -n "$NS" top pods --sort-by=memory --no-headers | awk 'NR==1 { print $1 }')
if [ -z "$top_pod" ]; then
  echo "solution: kubectl top pods -n $NS returned no pods" >&2
  exit 1
fi

deploy=$(kubectl --request-timeout=30s -n "$NS" get pod "$top_pod" -o jsonpath='{.metadata.labels.app}')
if [ -z "$deploy" ]; then
  echo "solution: could not resolve Deployment label for pod $top_pod" >&2
  exit 1
fi

echo "solution: scaling runaway consumer deploy/$deploy (pod $top_pod) to 0"
kubectl --request-timeout=60s -n "$NS" scale "deploy/$deploy" --replicas=0

for _ in $(seq 1 20); do
  if ! kubectl --request-timeout=20s -n "$NS" get pod "$top_pod" >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

# Wait for metrics-server's 15s scrape cycle to drop the terminated pod so
# kubectl top pods -n ledger reports only the three healthy pods (< 40Mi).
for _ in $(seq 1 15); do
  top_out=$(kubectl --request-timeout=20s -n "$NS" top pods --no-headers 2>/dev/null || true)
  if [ -n "$top_out" ] && ! printf '%s\n' "$top_out" | grep "$top_pod" >/dev/null; then
    echo "solution: remaining pods in $NS:"
    printf '%s\n' "$top_out"
    exit 0
  fi
  sleep 3
done

echo "solution: kubectl top pods -n $NS still listed $top_pod after scaling $deploy to 0" >&2
kubectl --request-timeout=20s -n "$NS" top pods >&2 || true
exit 1

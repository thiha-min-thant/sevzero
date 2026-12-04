#!/usr/bin/env bash
# Reference solution for k8s/security/runtime-threat-falco. Used only by sev
# validate. Identifies the compromised worker from Falco's live logs and scales
# only its Deployment to 0 replicas.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger
FALCO_NS=falco

alert=$(kubectl --request-timeout=30s -n "$FALCO_NS" logs ds/falco --tail=50 2>/dev/null | grep 'Ledger shadow access' | tail -n 1 || true)
if [ -z "$alert" ]; then
  echo "solution: no Ledger shadow access alert found in Falco logs" >&2
  exit 1
fi

pod=$(printf '%s\n' "$alert" | sed -n 's/.*pod=\([^ )]*\).*/\1/p')
if [ -z "$pod" ]; then
  echo "solution: could not parse pod name from Falco alert: $alert" >&2
  exit 1
fi

deploy=$(kubectl --request-timeout=30s -n "$NS" get pod "$pod" -o jsonpath='{.metadata.labels.app}')
if [ -z "$deploy" ]; then
  echo "solution: could not resolve Deployment label for pod $pod" >&2
  exit 1
fi

kubectl --request-timeout=60s -n "$NS" scale "deploy/$deploy" --replicas=0
for _ in $(seq 1 20); do
  if ! kubectl --request-timeout=20s -n "$NS" get pod "$pod" >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

# Wait for Falco's recent alert window to clear.
for _ in $(seq 1 12); do
  if ! kubectl --request-timeout=20s -n "$FALCO_NS" logs ds/falco --since=12s 2>/dev/null | grep 'Ledger shadow access' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: Falco is still logging Ledger shadow access alerts after scaling $deploy to 0" >&2
kubectl --request-timeout=20s -n "$FALCO_NS" logs ds/falco --tail=15 >&2 || true
exit 1

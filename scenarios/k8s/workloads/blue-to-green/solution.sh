#!/usr/bin/env bash
# Reference solution for k8s/workloads/blue-to-green: green is blue's
# manifest with the colour changed; the Service is switched once green is
# ready. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
NS=ledger

sed 's/blue/green/g' "$SEV_SCENARIO_DIR/manifests/10-phoenix-api-blue.yaml" \
  | kubectl --request-timeout=60s apply -f -
kubectl -n "$NS" rollout status deploy/phoenix-api-green --timeout=120s
kubectl --request-timeout=60s -n "$NS" patch svc phoenix-api --type=merge \
  -p '{"spec":{"selector":{"app":"phoenix-api","version":"green"}}}'

for _ in $(seq 1 30); do
  greens=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=5 2>/dev/null | grep -c 'ok: answered by phoenix-api-green-' || true)
  if [ "$greens" = "5" ]; then
    exit 0
  fi
  sleep 2
done
echo "solution: phoenix-web is not answered by green only" >&2
exit 1

#!/usr/bin/env bash
# Reference solution for k8s/networking/clusterset-discovery: creates
# ServiceExport phoenix-api in namespace ledger and waits for wren-mcs to
# reconcile the ServiceImport and clusterset.local DNS record.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
k() { kubectl --request-timeout=60s "$@"; }

cat <<'EOF' | k apply -f - >/dev/null
apiVersion: multicluster.x-k8s.io/v1alpha1
kind: ServiceExport
metadata:
  name: phoenix-api
  namespace: ledger
EOF

for _ in $(seq 1 30); do
  valid=$(k -n ledger get serviceexports phoenix-api -o jsonpath='{.status.conditions[?(@.type=="Valid")].status}' 2>/dev/null || true)
  last=$(k -n gameday logs deploy/phoenix-web --tail=1 2>/dev/null || true)
  if [ "$valid" = "True" ]; then
    case "$last" in
      *' api=ok(phoenix-api-'*') archive=fail(curl 6) cluster=ok') exit 0 ;;
    esac
  fi
  sleep 3
done

echo "solution: phoenix-web did not reach phoenix-api.ledger.svc.clusterset.local in time" >&2
exit 1

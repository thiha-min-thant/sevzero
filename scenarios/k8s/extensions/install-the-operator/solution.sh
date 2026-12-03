#!/usr/bin/env bash
# Reference solution for k8s/extensions/install-the-operator: install the CRD,
# RBAC and Deployment from ConfigMap wren-archiver-release in wren, configure
# WATCH_NAMESPACE=ledger, create ArchiveRule settlement-cold in ledger, and
# wait for wren-archiver to reconcile it. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger
OPS_NS=wren
CRD=archiverules.ledger.internal

kubectl --request-timeout=60s -n "$OPS_NS" get configmap wren-archiver-release -o jsonpath='{.data.crd\.yaml}' \
  | kubectl --request-timeout=60s apply -f -
kubectl wait --for=condition=Established "crd/$CRD" --timeout=60s

kubectl --request-timeout=60s -n "$OPS_NS" get configmap wren-archiver-release -o jsonpath='{.data.rbac\.yaml}' \
  | kubectl --request-timeout=60s apply -f -

kubectl --request-timeout=60s -n "$OPS_NS" get configmap wren-archiver-release -o jsonpath='{.data.operator\.yaml}' \
  | sed 's/value: default/value: ledger/' \
  | kubectl --request-timeout=60s apply -f -

kubectl -n "$OPS_NS" rollout status deploy/wren-archiver --timeout=120s

# An established CRD may take a moment to appear in discovery.
created=0
for _ in $(seq 1 20); do
  if kubectl --request-timeout=60s apply -f - <<'EOF' 2>/dev/null
apiVersion: ledger.internal/v1
kind: ArchiveRule
metadata:
  name: settlement-cold
  namespace: ledger
spec:
  source: settlement
  storageTier: cold
  retentionDays: 90
  compress: false
EOF
  then
    created=1
    break
  fi
  sleep 2
done
[ "$created" -eq 1 ] || { echo "solution: could not create ArchiveRule settlement-cold" >&2; exit 1; }

for _ in $(seq 1 25); do
  st=$(kubectl --request-timeout=20s -n "$NS" get archiverules.ledger.internal settlement-cold -o jsonpath='{.status.phase}|{.status.configMap}' 2>/dev/null || true)
  if [ "$st" = "Active|archive-settlement-cold" ] \
    && kubectl --request-timeout=20s -n "$OPS_NS" logs deploy/wren-archiver --tail=6 2>/dev/null \
      | grep 'settlement-cold: ConfigMap archive-settlement-cold kept, status written' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: wren-archiver did not reconcile settlement-cold" >&2
kubectl --request-timeout=20s -n "$OPS_NS" logs deploy/wren-archiver --tail=10 >&2 || true
kubectl --request-timeout=20s -n "$NS" get archiverules.ledger.internal,cm >&2 || true
exit 1

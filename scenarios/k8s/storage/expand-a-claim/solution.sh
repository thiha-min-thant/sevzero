#!/usr/bin/env bash
# Reference solution for k8s/storage/expand-a-claim: enables volume expansion
# in place on StorageClass ledger-csi, raises PVC phoenix-ledger-data to 5Gi,
# and waits until both the PVC status capacity and the bound PV report 5Gi.
# Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger
k() { kubectl --request-timeout=60s "$@"; }

k patch storageclass ledger-csi -p '{"allowVolumeExpansion":true}' >/dev/null
k -n "$NS" patch pvc phoenix-ledger-data -p '{"spec":{"resources":{"requests":{"storage":"5Gi"}}}}' >/dev/null

pv_name=$(k -n "$NS" get pvc phoenix-ledger-data -o jsonpath='{.spec.volumeName}')
for _ in $(seq 1 45); do
  pvc_cap=$(k -n "$NS" get pvc phoenix-ledger-data -o jsonpath='{.status.capacity.storage}' 2>/dev/null || true)
  pv_cap=$(k get pv "$pv_name" -o jsonpath='{.spec.capacity.storage}' 2>/dev/null || true)
  if [ "$pvc_cap" = "5Gi" ] && [ "$pv_cap" = "5Gi" ]; then
    exit 0
  fi
  sleep 2
done
echo "solution: timed out waiting for PVC/PV expansion to 5Gi (pvc=${pvc_cap:-unset}, pv=${pv_cap:-unset})" >&2
exit 1

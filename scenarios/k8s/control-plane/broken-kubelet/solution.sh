#!/usr/bin/env bash
# Reference fix for k8s/control-plane/broken-kubelet.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_CLUSTER:?SEV_CLUSTER must be set}"

NS=ledger
WORKER="${SEV_CLUSTER}-worker"
UNIT_DROPIN="/etc/systemd/system/kubelet.service.d/10-kubeadm.conf"

k() { kubectl --request-timeout=20s "$@"; }

docker exec "$WORKER" sed -i 's|--config=/var/lib/kubelet/config\.yml|--config=/var/lib/kubelet/config.yaml|g' "$UNIT_DROPIN" </dev/null
docker exec "$WORKER" systemctl daemon-reload </dev/null
docker exec "$WORKER" systemctl restart kubelet </dev/null

k wait --for=condition=Ready "node/$WORKER" --timeout=90s >/dev/null
k -n "$NS" rollout status deploy/phoenix-api --timeout=90s >/dev/null

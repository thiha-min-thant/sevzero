#!/usr/bin/env bash
# Prepares k8s/resources/build-limit-range: a clean ledger namespace with no
# LimitRange or ResourceQuota yet. Runs on the host with kubectl only, bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
k() { kubectl --request-timeout=20s "$@"; }

die() {
  echo "setup: $*" >&2
  k -n "$NS" get limitrange,resourcequota,deploy,pods >&2 || true
  exit 1
}

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k annotate namespace "$NS" "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag namespace $NS"

lr_count=$(k -n "$NS" get limitrange -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)
rq_count=$(k -n "$NS" get resourcequota -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)
if [ -n "$lr_count" ] || [ -n "$rq_count" ]; then
  die "namespace $NS is not clean (limitranges: ${lr_count:-none}; quotas: ${rq_count:-none})"
fi

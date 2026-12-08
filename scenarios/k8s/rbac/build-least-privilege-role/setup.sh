#!/usr/bin/env bash
# Prepares the starting state for k8s/rbac/build-least-privilege-role:
# namespace ledger with collateral ConfigMap app-settings and Secret
# db-credentials, all tagged with SEV_NONCE.
# Runs on the host with kubectl only, written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
k() { kubectl --request-timeout=60s "$@"; }
mark() { echo "setup: +${SECONDS}s $*"; }
die() {
  echo "setup: $*" >&2
  kubectl --request-timeout=10s -n "$NS" get all >&2 || true
  exit 1
}

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/10-app-settings.yaml >/dev/null || die "could not create ConfigMap app-settings"
k apply -f manifests/20-db-credentials.yaml >/dev/null || die "could not create Secret db-credentials"
k annotate namespace "$NS" "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag namespace $NS"
k -n "$NS" annotate configmap app-settings "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag ConfigMap app-settings"
k -n "$NS" annotate secret db-credentials "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag Secret db-credentials"
mark "namespace $NS, ConfigMap app-settings, and Secret db-credentials ready"

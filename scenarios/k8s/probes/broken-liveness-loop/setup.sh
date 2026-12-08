#!/usr/bin/env bash
# Prepares k8s/probes/broken-liveness-loop: a healthy HTTP service in namespace
# ledger whose livenessProbe targets the wrong port, causing continuous restarts.
# Runs on the host with kubectl only, written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
k() { kubectl --request-timeout=20s "$@"; }

die() {
  echo "setup: $*" >&2
  k -n "$NS" get pods >&2 || true
  k -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/10-deployment.yaml >/dev/null || die "could not apply phoenix-api"

# Tag collateral resources with the session nonce so check.sh can detect
# recreating the namespace or Deployment instead of editing in place.
k annotate namespace "$NS" "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag namespace $NS"
k -n "$NS" annotate deploy phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag phoenix-api"

# Wait until the broken liveness probe triggers at least one container restart.
restarts=0
i=0
while [ "$i" -lt 60 ]; do
  restarts=$(k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}' 2>/dev/null || true)
  case "${restarts:-0}" in
    [1-9]*)
      exit 0
      ;;
  esac
  sleep 2
  i=$(( i + 1 ))
done

die "phoenix-api did not restart from its broken liveness probe (restarts: ${restarts:-none})"

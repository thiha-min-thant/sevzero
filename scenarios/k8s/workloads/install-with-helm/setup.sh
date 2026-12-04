#!/usr/bin/env bash
# Prepares the starting state for k8s/workloads/install-with-helm: namespaces
# ledger and wren, phoenix-web running in ledger polling
# phoenix-release-api:8080, and the staged Helm v2 chart inside an immutable
# ConfigMap in wren. Host script: bash 3.2, kubectl only (no helm dependency).
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
OPS_NS=wren
DEADLINE=$(( $(date +%s) + 270 ))
budget() {
  local want=$1 left
  left=$(( DEADLINE - $(date +%s) ))
  if [ "$left" -lt 1 ]; then left=1; fi
  if [ "$left" -lt "$want" ]; then echo "$left"; else echo "$want"; fi
}
k() { kubectl --request-timeout=60s "$@"; }
mark() { echo "setup: +$SECONDS""s $*"; }
die() {
  echo "setup: $*" >&2
  kubectl --request-timeout=10s -n "$NS" get all >&2 || true
  kubectl --request-timeout=10s -n "$OPS_NS" get all,cm >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create the namespaces"
k apply -f manifests/10-phoenix-web.yaml >/dev/null || die "could not apply phoenix-web"
# The nonce on phoenix-web lets check.sh tell the deployed object from a
# recreated look-alike; this is its only update, so metadata.generation is 2.
k -n "$NS" annotate deploy phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag phoenix-web"

k -n "$OPS_NS" create configmap phoenix-helm-chart \
  --from-file=Chart.yaml=manifests/staged/chart/Chart.yaml \
  --from-file=values.yaml=manifests/staged/chart/values.yaml \
  --from-file=templates_deployment.yaml=manifests/staged/chart/templates/deployment.yaml \
  --from-file=templates_service.yaml=manifests/staged/chart/templates/service.yaml \
  --from-file=templates_configmap.yaml=manifests/staged/chart/templates/configmap.yaml \
  --from-file=templates_serviceaccount.yaml=manifests/staged/chart/templates/serviceaccount.yaml \
  --from-file=templates_legacy-job.yaml=manifests/staged/chart/templates/legacy-job.yaml >/dev/null \
  || die "could not create ConfigMap phoenix-helm-chart"
k -n "$OPS_NS" annotate configmap phoenix-helm-chart "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag ConfigMap phoenix-helm-chart"
k -n "$OPS_NS" patch configmap phoenix-helm-chart --type=merge -p '{"immutable":true}' >/dev/null \
  || die "could not mark ConfigMap phoenix-helm-chart immutable"

kubectl -n "$NS" rollout status deploy/phoenix-web --timeout="$(budget 150)s" >/dev/null \
  || die "phoenix-web did not roll out"
mark "staged Helm chart is ready in wren/phoenix-helm-chart; phoenix-web is polling phoenix-release-api"

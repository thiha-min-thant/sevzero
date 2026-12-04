#!/usr/bin/env bash
# Prepares the starting state for k8s/workloads/kustomize-prod-overlay:
# namespaces ledger and wren, phoenix-web running in ledger polling
# prod-phoenix-api:8080, and the staged Kustomize base manifests inside an
# immutable ConfigMap in wren. Host script: bash 3.2, kubectl only.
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

k -n "$OPS_NS" create configmap phoenix-kustomize-base \
  --from-file=kustomization.yaml=manifests/staged/kustomization.yaml \
  --from-file=deployment.yaml=manifests/staged/deployment.yaml \
  --from-file=service.yaml=manifests/staged/service.yaml >/dev/null \
  || die "could not create ConfigMap phoenix-kustomize-base"
k -n "$OPS_NS" annotate configmap phoenix-kustomize-base "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag ConfigMap phoenix-kustomize-base"
k -n "$OPS_NS" patch configmap phoenix-kustomize-base --type=merge -p '{"immutable":true}' >/dev/null \
  || die "could not mark ConfigMap phoenix-kustomize-base immutable"

kubectl -n "$NS" rollout status deploy/phoenix-web --timeout="$(budget 150)s" >/dev/null \
  || die "phoenix-web did not roll out"
mark "staged Kustomize base is ready in wren/phoenix-kustomize-base; phoenix-web is polling prod-phoenix-api"

#!/usr/bin/env bash
# Prepares the starting state for k8s/extensions/install-the-operator: namespaces
# ledger and wren, phoenix-api running in ledger, and the staged release
# manifests for wren-archiver in an immutable ConfigMap in wren. Nothing is
# installed yet; the trainee installs and configures the operator and creates
# the ArchiveRule for it to reconcile. Host script: bash 3.2, kubectl only.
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
k apply -f manifests/10-phoenix-api.yaml >/dev/null || die "could not apply phoenix-api"
# The nonce on a Deployment lets check.sh tell the deployed object from a
# recreated look-alike; this is its only update, so metadata.generation is 2.
k -n "$NS" annotate deploy phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag phoenix-api"

k -n "$OPS_NS" create configmap wren-archiver-release \
  --from-file=crd.yaml=manifests/staged/crd.yaml \
  --from-file=rbac.yaml=manifests/staged/rbac.yaml \
  --from-file=operator.yaml=manifests/staged/operator.yaml >/dev/null \
  || die "could not create ConfigMap wren-archiver-release"
k -n "$OPS_NS" annotate configmap wren-archiver-release "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag ConfigMap wren-archiver-release"
k -n "$OPS_NS" patch configmap wren-archiver-release --type=merge -p '{"immutable":true}' >/dev/null \
  || die "could not mark ConfigMap wren-archiver-release immutable"

kubectl -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget 150)s" >/dev/null \
  || die "phoenix-api did not roll out"
mark "staged manifests are ready in wren/wren-archiver-release; operator is not installed yet"

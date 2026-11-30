#!/usr/bin/env bash
# Prepares the starting state for k8s/upgrades/removed-api-versions:
# phoenix-api running, and its release manifests in a ConfigMap, written for
# API versions this cluster no longer serves. The trainee brings the three
# objects in. Runs on the host with kubectl only, written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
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
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k apply -f manifests/10-phoenix-api.yaml -f manifests/30-release.yaml >/dev/null || die "could not apply phoenix-api and its release"
# The nonce on the Deployment lets check.sh tell the deployed object from a
# recreated look-alike; this is its only update, so metadata.generation is 2.
k -n "$NS" annotate deploy phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag phoenix-api"
kubectl -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget 150)s" >/dev/null || die "phoenix-api did not roll out"
# The symptom: the stored manifests are refused, kind by kind. The dry run
# changes nothing; the manifest comes from the pipe, not from this script's
# standard input.
refused=$(k -n "$NS" get configmap phoenix-release -o jsonpath='{.data.release\.yaml}' | kubectl --request-timeout=60s apply --dry-run=server -f - 2>&1 || true)
printf '%s\n' "$refused" | grep 'no matches for kind' >/dev/null || die "the cluster did not refuse the stored release: $refused"
mark "the stored release is refused: three API versions are gone"

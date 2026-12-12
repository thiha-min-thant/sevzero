#!/usr/bin/env bash
# Sets up k8s/workloads/diagnose-crash-logs: creates ConfigMap
# ledger-importer-config, collateral Deployment wren-heartbeat, and Deployment
# phoenix-importer (which crashes on startup because LEDGER_MODE=strict is not
# set). Waits for CrashLoopBackOff and the error message in container logs.
# Host script: bash 3.2, kubectl only.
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
  kubectl --request-timeout=10s -n "$NS" get all,cm >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}
hash_uid() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$1" "$SEV_NONCE" | sha256sum)
  else
    digest=$(printf '%s:%s' "$1" "$SEV_NONCE" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}

kubectl wait --for=condition=Ready nodes --all --timeout="$(budget 60)s" >/dev/null \
  || die "node did not become Ready"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/05-configmap.yaml >/dev/null || die "could not apply ledger-importer-config"
k apply -f manifests/10-phoenix-importer.yaml >/dev/null || die "could not apply phoenix-importer"
k apply -f manifests/20-wren-heartbeat.yaml >/dev/null || die "could not apply wren-heartbeat"

cm_uid=$(k -n "$NS" get configmap ledger-importer-config -o jsonpath='{.metadata.uid}') || die "could not read ConfigMap uid"
imp_uid=$(k -n "$NS" get deploy phoenix-importer -o jsonpath='{.metadata.uid}') || die "could not read phoenix-importer uid"
hb_uid=$(k -n "$NS" get deploy wren-heartbeat -o jsonpath='{.metadata.uid}') || die "could not read wren-heartbeat uid"
for v in "$cm_uid" "$imp_uid" "$hb_uid"; do
  [ -n "$v" ] || die "an object uid was empty"
done

k annotate namespace "$NS" \
  "ledger.internal/cm-uid-hash=$(hash_uid "$cm_uid")" \
  "ledger.internal/importer-uid-hash=$(hash_uid "$imp_uid")" \
  "ledger.internal/heartbeat-uid-hash=$(hash_uid "$hb_uid")" \
  --overwrite >/dev/null || die "could not record uid hashes on namespace $NS"

kubectl -n "$NS" rollout status deploy/wren-heartbeat --timeout="$(budget 150)s" >/dev/null \
  || die "wren-heartbeat did not roll out"

while [ "$(date +%s)" -lt "$DEADLINE" ]; do
  reason=$(k -n "$NS" get pods -l app=phoenix-importer -o jsonpath='{.items[0].status.containerStatuses[0].state.waiting.reason}' 2>/dev/null || true)
  if [ "$reason" = "CrashLoopBackOff" ] \
    && k -n "$NS" logs deploy/phoenix-importer 2>/dev/null | grep 'LEDGER_MODE' >/dev/null; then
    mark "phoenix-importer is in CrashLoopBackOff logging missing LEDGER_MODE"
    exit 0
  fi
  sleep 3
done

die "symptom never appeared (phoenix-importer did not reach CrashLoopBackOff with LEDGER_MODE error)"

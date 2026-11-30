#!/usr/bin/env bash
# Prepares the starting state for k8s/extensions/schedule-a-report: a
# CustomResourceDefinition for ReportSchedule and one object of that kind.
# Nothing is broken; the trainee creates a second object. Runs on the host
# with kubectl only, written for bash 3.2.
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

CRD=reportschedules.ledger.internal

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k apply -f manifests/10-reportschedule-crd.yaml >/dev/null || die "could not create the CustomResourceDefinition"
kubectl wait --for=condition=Established "crd/$CRD" --timeout="$(budget 60)s" >/dev/null \
  || die "the API server did not establish $CRD"
# An established kind is listed by the API a moment later; until then an
# object of it is refused as unknown.
made=0
for _ in $(seq 1 20); do
  if k apply -f manifests/20-weekly-summary.yaml >/dev/null 2>&1; then
    made=1
    break
  fi
  sleep 2
done
[ "$made" -eq 1 ] || die "could not create the ReportSchedule weekly-summary: $(k apply -f manifests/20-weekly-summary.yaml 2>&1 || true)"
# Neither is to be touched: the nonce says it is the object setup created,
# and generation 1 that its spec was never edited (annotations do not move
# the generation of a CustomResourceDefinition or of a custom resource).
k annotate crd "$CRD" "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the CustomResourceDefinition"
k -n "$NS" annotate reportschedule weekly-summary "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the ReportSchedule"
mark "the kind ReportSchedule is served and weekly-summary exists"

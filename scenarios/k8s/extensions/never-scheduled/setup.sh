#!/usr/bin/env bash
# Injects the fault for k8s/extensions/never-scheduled: the operator's Role
# has no rule for the status subresource of the kind it reconciles. It keeps
# the CronJobs and is refused when it writes status. Runs on the host with
# kubectl only, written for bash 3.2.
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
  if k apply -f manifests/20-reportschedules.yaml >/dev/null 2>&1; then
    made=1
    break
  fi
  sleep 2
done
[ "$made" -eq 1 ] || die "could not create the ReportSchedules: $(k apply -f manifests/20-reportschedules.yaml 2>&1 || true)"
k apply -f manifests/30-wren-operator-rbac.yaml -f manifests/40-wren-operator.yaml >/dev/null || die "could not apply the operator"
# Not to be touched: nonce and generation 2 on the Deployment; nonce and
# generation 1 on the definition and on the two objects (annotations do not
# move those, and neither does a status that is a subresource).
k -n "$NS" annotate deploy wren-operator "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the Deployment"
k annotate crd "$CRD" "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the CustomResourceDefinition"
k -n "$NS" annotate reportschedule weekly-summary nightly-settlement "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the ReportSchedules"
kubectl -n "$NS" rollout status deploy/wren-operator --timeout="$(budget 150)s" >/dev/null || die "wren-operator did not roll out"

# The symptom: the operator keeps the CronJobs and is refused the status.
seen=0
for _ in $(seq 1 30); do
  if k -n "$NS" logs deploy/wren-operator --tail=4 2>/dev/null | grep 'cannot write status (HTTP 403)' >/dev/null; then
    seen=1
    break
  fi
  sleep 3
done
[ "$seen" -eq 1 ] || die "wren-operator is not being refused the status: $(k -n "$NS" logs deploy/wren-operator --tail=4 2>&1 || true)"
jobs=$(k -n "$NS" get cronjobs -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}') || die "could not list the CronJobs"
[ "$jobs" = "report-nightly-settlement report-weekly-summary " ] || die "the operator did not create both CronJobs (found: $jobs)"
phases=$(k -n "$NS" get reportschedules -o jsonpath='{range .items[*]}{.status.phase}{end}') || die "could not read the ReportSchedules"
[ -z "$phases" ] || die "a ReportSchedule already has a phase: $phases"
mark "the operator keeps the CronJobs and is refused when it writes status"

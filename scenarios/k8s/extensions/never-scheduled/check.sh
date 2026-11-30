#!/usr/bin/env bash
# Grades k8s/extensions/never-scheduled. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - writing the status by hand (the operator is still refused)
#   - binding the operator's account to cluster-admin, admin or edit, or a
#     rule with wildcards
#   - a ClusterRoleBinding: the operator works in one namespace
#   - taking the status subresource out of the definition, or editing the
#     operator or the ReportSchedules
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
NS=ledger
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
# untouched DEPLOY NAMESPACE REPLICAS: the Deployment is the one setup
# deployed (nonce), has not been edited since (generation 2) and still asks
# for the replicas it was deployed with.
untouched() {
  local name=$1 ns=$2 want=$3 line nonce generation replicas
  line=$(k -n "$ns" get deploy "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}' 2>/dev/null)
  IFS='|' read -r nonce generation replicas <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "Deployment $name in $ns is not the one that was deployed (recreated or missing); it was not to be touched"
  elif [ "$generation" != "2" ]; then
    say_fail "Deployment $name in $ns was edited after it was deployed (generation ${generation:-unset}); it was not to be changed"
  elif [ "$replicas" != "$want" ]; then
    say_fail "Deployment $name in $ns was scaled to ${replicas:-0} replicas; it runs $want"
  fi
}
AS="system:serviceaccount:$NS:wren-operator"
# can_i VERB RESOURCE [FLAGS]: yes or no for the operator's account, with the
# groups every ServiceAccount token carries. It never fails the script. A
# subresource is asked for with --subresource: "reportschedules/status" would
# be the ReportSchedule that is named status.
can_i() {
  local out
  out=$(k auth can-i "$@" --as="$AS" --as-group=system:serviceaccounts \
    --as-group="system:serviceaccounts:$NS" --as-group=system:authenticated 2>/dev/null) || true
  echo "${out:-no}"
}
CRD=reportschedules.ledger.internal

# as_deployed RESOURCE NAME [NAMESPACE]: an object that was not to be
# touched. The nonce says it is the one setup created; generation 1 says
# its spec was never edited.
as_deployed() {
  local line nonce generation
  if [ -n "${3:-}" ]; then
    line=$(k -n "$3" get "$1" "$2" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}' 2>/dev/null)
  else
    line=$(k get "$1" "$2" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}' 2>/dev/null)
  fi
  IFS='|' read -r nonce generation <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "$1 $2 is not the one that was there (recreated or missing); it was not to be touched"
  elif [ "$generation" != "1" ]; then
    say_fail "$1 $2 was edited (generation $generation); it was not to be changed"
  fi
}

# 1. Collateral: the operator, the definition and the two objects.
untouched wren-operator "$NS" 1
as_deployed crd "$CRD"
as_deployed "$CRD" weekly-summary "$NS"
as_deployed "$CRD" nightly-settlement "$NS"
account=$(k -n "$NS" get deploy wren-operator -o jsonpath='{.spec.template.spec.serviceAccountName}' 2>/dev/null)
if [ "$account" != "wren-operator" ]; then
  say_fail "wren-operator runs as ServiceAccount '${account:-default}'; it keeps its own account"
fi

# 2. Repaired at the cause: the account may write the status, in its
#    namespace, and got nothing beyond that.
if [ "$(can_i patch reportschedules.ledger.internal --subresource=status -n "$NS")" != "yes" ]; then
  say_fail "$AS may not patch reportschedules/status in $NS: the operator is still refused, whatever a status says that was written by hand"
fi
too_much() {
  local what=$1
  shift
  if [ "$(can_i "$@")" = "yes" ]; then
    say_fail "the operator's account now $what; it needs to read ReportSchedules, write their status and keep CronJobs in $NS, and nothing else"
  fi
}
too_much "may patch reportschedules/status in every namespace (a cluster-wide grant)" patch reportschedules.ledger.internal --subresource=status --all-namespaces
too_much "may delete ReportSchedules" delete reportschedules.ledger.internal -n "$NS"
too_much "may change the spec of ReportSchedules" patch reportschedules.ledger.internal -n "$NS"
too_much "may read Secrets in $NS" get secrets -n "$NS"
too_much "may delete Pods in $NS" delete pods -n "$NS"
too_much "has wildcard rights in $NS" '*' '*' -n "$NS"
too_much "may change Roles in $NS" patch roles.rbac.authorization.k8s.io -n "$NS"

# 3. The symptom is gone, and it is the operator that made it go: both
#    objects are Scheduled, and its log says it wrote each status.
if [ "$fail" -eq 0 ]; then
  ok=0
  log=""
  phases=""
  for _ in $(seq 1 12); do
    phases=$(k -n "$NS" get reportschedules -o jsonpath='{range .items[*]}{.metadata.name}={.status.phase}/{.status.cronJob} {end}' 2>/dev/null)
    log=$(k -n "$NS" logs deploy/wren-operator --tail=4 2>/dev/null)
    if [ "$phases" = "nightly-settlement=Scheduled/report-nightly-settlement weekly-summary=Scheduled/report-weekly-summary " ] \
      && printf '%s\n' "$log" | grep 'nightly-settlement: CronJob report-nightly-settlement kept, status written' >/dev/null \
      && printf '%s\n' "$log" | grep 'weekly-summary: CronJob report-weekly-summary kept, status written' >/dev/null; then
      ok=1
      break
    fi
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    say_fail "the operator has not recorded both reports as Scheduled (now: ${phases:-nothing}); its latest line: $(printf '%s\n' "$log" | tail -n 1 | cut -d' ' -f2-)"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: wren-operator may write the status of ReportSchedules in ledger and nothing more than it needs, and both reports are Scheduled by its own hand"

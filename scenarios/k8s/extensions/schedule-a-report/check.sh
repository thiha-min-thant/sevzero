#!/usr/bin/env bash
# Grades k8s/extensions/schedule-a-report. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - loosening the definition (its schema, its versions) to get a value in
#   - renaming or editing weekly-summary instead of creating a second object
#   - a ConfigMap or a CronJob with the same name instead of a ReportSchedule
#   - leaving retentionDays to its default, or the schedule in another
#     time zone's hour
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

as_deployed crd "$CRD"
as_deployed reportschedules.ledger.internal weekly-summary "$NS"

# The object that was asked for. The API server has already held it against
# the definition's schema, so what is read here are values it accepted.
line=$(k -n "$NS" get reportschedules.ledger.internal nightly-settlement -o jsonpath='{.spec.schedule}{"|"}{.spec.format}{"|"}{.spec.owner}{"|"}{.spec.retentionDays}{"|"}{.spec.suspend}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no ReportSchedule nightly-settlement in $NS (kubectl api-resources --api-group=ledger.internal names the kind, kubectl explain reportschedule.spec its fields)"
else
  IFS='|' read -r schedule format owner days suspend <<EOT
$line
EOT
  case "$schedule" in
    '30 2 * * *'|'30 02 * * *') ;;
    *) say_fail "nightly-settlement's schedule is '$schedule'; every day at 02:30 UTC is '30 2 * * *' (minute, hour, day of month, month, day of week)" ;;
  esac
  if [ "$format" != "parquet" ]; then
    say_fail "nightly-settlement's format is '${format:-unset}'; asked for: parquet"
  fi
  if [ "$owner" != "settlement" ]; then
    say_fail "nightly-settlement's owner is '${owner:-unset}'; the team to page is settlement"
  fi
  if [ "$days" != "30" ]; then
    say_fail "nightly-settlement keeps its reports for ${days:-an unset number of} days (7 is the definition's default); asked for: 30"
  fi
  if [ "$suspend" = "true" ]; then
    say_fail "nightly-settlement is suspended; it has to build its reports"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: ReportSchedule nightly-settlement is in, with the values asked for, and the definition and weekly-summary are as they were"

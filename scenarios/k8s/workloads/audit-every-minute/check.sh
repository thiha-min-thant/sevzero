#!/usr/bin/env bash
# Grades k8s/workloads/audit-every-minute. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - a bare Job or a Deployment with a sleep loop instead of a CronJob
#   - the deadline or the retry count on the wrong level (pod instead of Job)
#   - restartPolicy OnFailure, which retries inside the pod
#   - a CronJob that is right on paper and has never completed a run
#   - a hand-made Job named like a run (it is not owned by the CronJob)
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

untouched phoenix-api "$NS" 1
untouched phoenix-web "$NS" 1
answer=""

line=$(k -n "$NS" get cronjob phoenix-audit -o jsonpath='{.spec.schedule}{"|"}{.spec.concurrencyPolicy}{"|"}{.spec.successfulJobsHistoryLimit}{"|"}{.spec.failedJobsHistoryLimit}{"|"}{.spec.suspend}{"|"}{.spec.jobTemplate.spec.activeDeadlineSeconds}{"|"}{.spec.jobTemplate.spec.backoffLimit}{"|"}{.spec.jobTemplate.spec.template.spec.restartPolicy}{"|"}{.spec.jobTemplate.spec.template.spec.containers[*].image}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no CronJob phoenix-audit in $NS"
else
  IFS='|' read -r schedule concurrency keep_ok keep_failed suspend deadline backoff restart image <<EOT
$line
EOT
  case "$(echo "$schedule" | tr -s ' ')" in
    '* * * * *'|'*/1 * * * *') ;;
    *) say_fail "the schedule '$schedule' is not every minute" ;;
  esac
  if [ "$concurrency" != "Forbid" ]; then
    say_fail "concurrencyPolicy is '${concurrency:-Allow}': a run that is due while the previous one is going must be skipped"
  fi
  if [ "$keep_ok" != "2" ] || [ "$keep_failed" != "1" ]; then
    say_fail "the history limits are ${keep_ok:-unset} successful and ${keep_failed:-unset} failed; asked for: 2 and 1"
  fi
  if [ "$suspend" = "true" ]; then
    say_fail "the CronJob is suspended"
  fi
  if [ "$deadline" != "20" ]; then
    say_fail "a run must be terminated after 20 seconds; the Job's activeDeadlineSeconds is '${deadline:-unset}' (the pod has a field of the same name: it is the Job's that counts here)"
  fi
  if [ "$backoff" != "0" ]; then
    say_fail "the Job's backoffLimit is '${backoff:-unset}': a failed run would be retried with a new pod"
  fi
  if [ "$restart" != "Never" ]; then
    say_fail "restartPolicy is '${restart:-unset}': a failed container would be restarted in place, which is a retry"
  fi
  if [ "$image" != "quay.io/curl/curl:8.22.0" ]; then
    say_fail "the run uses '${image:-nothing}', not quay.io/curl/curl:8.22.0"
  fi

  # It behaves: a Job the CronJob made has succeeded, and its log is the
  # name of a phoenix-api pod.
  jobs=$(k -n "$NS" get jobs --sort-by=.metadata.creationTimestamp -o jsonpath='{range .items[*]}{.metadata.name}|{.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}|{.status.succeeded}{"\n"}{end}' 2>/dev/null)
  newest=""
  runs=0
  while IFS='|' read -r name owner succeeded; do
    [ "$owner" = "CronJob/phoenix-audit" ] || continue
    runs=$(( runs + 1 ))
    if [ "$succeeded" = "1" ]; then newest=$name; fi
  done <<EOT
$jobs
EOT
  if [ -z "$newest" ] && [ "$runs" -eq 0 ]; then
    say_fail "phoenix-audit has not run yet; the first run starts at the next full minute (kubectl -n $NS get jobs --watch), then check again"
  elif [ -z "$newest" ]; then
    say_fail "phoenix-audit has run $runs time(s) and none succeeded: kubectl -n $NS get jobs, then kubectl -n $NS logs job/<name>"
  else
    answer=$(k -n "$NS" logs "job/$newest" --tail=3 2>/dev/null)
    if ! printf '%s\n' "$answer" | grep -E '^phoenix-api-[a-z0-9]+-[a-z0-9]+$' >/dev/null; then
      say_fail "the log of run $newest is not the name of a phoenix-api pod: '${answer:-empty}'"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-audit runs every minute within its limits, and its latest run recorded $answer"

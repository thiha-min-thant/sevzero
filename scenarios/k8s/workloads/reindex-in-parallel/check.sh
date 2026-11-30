#!/usr/bin/env bash
# Grades k8s/workloads/reindex-in-parallel. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - six bare pods, or a Deployment, instead of a Job
#   - parallelism 6 (everything at once) or 1 (one at a time)
#   - restartPolicy OnFailure; no deadline; no clean-up
#   - a Job that is right on paper and has not completed its six runs
#   - a Job that sleeps and never calls phoenix-api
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

line=$(k -n "$NS" get job phoenix-reindex -o jsonpath='{.spec.completions}{"|"}{.spec.parallelism}{"|"}{.spec.backoffLimit}{"|"}{.spec.activeDeadlineSeconds}{"|"}{.spec.ttlSecondsAfterFinished}{"|"}{.spec.template.spec.restartPolicy}{"|"}{.spec.template.spec.containers[*].image}{"|"}{.status.succeeded}{"|"}{.status.failed}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no Job phoenix-reindex in $NS"
else
  IFS='|' read -r completions parallelism backoff deadline ttl restart image succeeded failed <<EOT
$line
EOT
  if [ "$completions" != "6" ] || [ "$parallelism" != "2" ]; then
    say_fail "the Job asks for ${completions:-1} completions, ${parallelism:-1} in parallel; asked for: 6 and 2"
  fi
  if [ "$backoff" != "3" ]; then
    say_fail "backoffLimit is '${backoff:-unset}'; at most three retries for the whole Job was asked for"
  fi
  if [ "$deadline" != "150" ]; then
    say_fail "activeDeadlineSeconds is '${deadline:-unset}'; the Job is to be given up on after 150 seconds"
  fi
  if [ "$ttl" != "600" ]; then
    say_fail "ttlSecondsAfterFinished is '${ttl:-unset}'; the Job is to be removed 10 minutes after it finishes"
  fi
  if [ "$restart" != "Never" ]; then
    say_fail "restartPolicy is '${restart:-unset}': a failed container would be restarted in place instead of the run starting again as a new pod"
  fi
  if [ "$image" != "quay.io/curl/curl:8.22.0" ]; then
    say_fail "the runs use '${image:-nothing}', not quay.io/curl/curl:8.22.0"
  fi

  # It behaves: six runs succeeded, and each logged a phoenix-api pod.
  if [ "${succeeded:-0}" != "6" ]; then
    say_fail "${succeeded:-0} of 6 runs have succeeded so far (${failed:-0} failed): kubectl -n $NS get job phoenix-reindex --watch, then check again"
  else
    named=$(k -n "$NS" logs -l batch.kubernetes.io/job-name=phoenix-reindex --tail=2 2>/dev/null | grep -o 'phoenix-api-[a-z0-9]*-[a-z0-9]*' | wc -l | tr -d ' ')
    if [ "${named:-0}" -lt 6 ]; then
      say_fail "${named:-0} of the six runs logged the name of a phoenix-api pod; each run is the curl command from the brief"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-reindex completed six runs two at a time, within its limits"

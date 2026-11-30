#!/usr/bin/env bash
# Grades k8s/upgrades/removed-api-versions. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - objects of the right kinds that no longer mean the same (another
#     schedule, a budget that selects nothing, another backend or path type)
#   - the ingress class left in the annotation, or dropped
#   - only one or two of the three objects
#   - phoenix-api or its Service changed along the way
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

untouched phoenix-api "$NS" 2

T='{.spec.jobTemplate.spec.template.spec'
line=$(k -n "$NS" get cronjob phoenix-report -o jsonpath='{.spec.schedule}{"|"}{.spec.concurrencyPolicy}{"|"}{.spec.successfulJobsHistoryLimit}{"|"}'"$T"'.restartPolicy}{"|"}'"$T"'.containers[*].image}{"|"}'"$T"'.containers[0].command[2]}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no CronJob phoenix-report in $NS"
else
  IFS='|' read -r schedule policy history restart image command <<EOT
$line
EOT
  if [ "$schedule" != '*/15 * * * *' ] || [ "$policy" != "Forbid" ] || [ "$history" != "1" ]; then
    say_fail "the CronJob no longer means the same: schedule '$schedule', concurrencyPolicy ${policy:-unset}, successfulJobsHistoryLimit ${history:-unset}"
  fi
  if [ "$restart" != "Never" ] || [ "$image" != "quay.io/curl/curl:8.22.0" ] \
    || [ "$command" != "curl -fsS --max-time 5 http://phoenix-api.ledger.svc.cluster.local:8080/hostname" ]; then
    say_fail "the CronJob's pod is not the stored one (restartPolicy ${restart:-unset}, image ${image:-none}, command: ${command:-none})"
  fi
fi

budget=""
for _ in 1 2 3 4; do
  budget=$(k -n "$NS" get poddisruptionbudget phoenix-api -o jsonpath='{.spec.minAvailable}{"|"}{.spec.selector.matchLabels.app}{"|"}{.status.expectedPods}' 2>/dev/null)
  case "$budget" in ''|*'|2') break ;; esac
  sleep 2
done
if [ -z "$budget" ]; then
  say_fail "there is no PodDisruptionBudget phoenix-api in $NS"
else
  IFS='|' read -r min_available selects covered <<EOT
$budget
EOT
  if [ "$min_available" != "1" ] || [ "$selects" != "phoenix-api" ]; then
    say_fail "the PodDisruptionBudget no longer means the same: minAvailable ${min_available:-unset}, selecting app=${selects:-nothing}"
  elif [ "$covered" != "2" ]; then
    say_fail "the PodDisruptionBudget covers ${covered:-0} pods, not the two phoenix-api pods (kubectl -n $NS get pdb phoenix-api)"
  fi
fi

P='{.spec.rules[0].http.paths[0]'
line=$(k -n "$NS" get ingress phoenix-api -o jsonpath='{.spec.ingressClassName}{"|"}{.metadata.annotations.kubernetes\.io/ingress\.class}{"|"}{.spec.rules[*].host}{"|"}'"$P"'.path}{"|"}'"$P"'.pathType}{"|"}'"$P"'.backend.service.name}{"|"}'"$P"'.backend.service.port.number}{"|"}'"$P"'.backend.service.port.name}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no Ingress phoenix-api in $NS"
else
  IFS='|' read -r class annotation host path path_type service port_number port_name <<EOT
$line
EOT
  if [ "$class" != "nginx" ]; then
    say_fail "the Ingress has spec.ingressClassName '${class:-unset}'; its class, nginx, belongs in that field now"
  fi
  if [ -n "$annotation" ]; then
    say_fail "the Ingress still carries the kubernetes.io/ingress.class annotation; the field replaced it"
  fi
  if [ "$host" != "phoenix.ledger.example" ] || [ "$path" != "/api" ] || [ "$path_type" != "Prefix" ]; then
    say_fail "the Ingress no longer means the same: host '${host:-none}', path '${path:-none}', pathType ${path_type:-unset}"
  fi
  if [ "$service" != "phoenix-api" ] || { [ "$port_number" != "8080" ] && [ "$port_name" != "http" ]; }; then
    say_fail "the Ingress sends to Service '${service:-none}' port '${port_number:-$port_name}', not to phoenix-api on 8080"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the CronJob, the PodDisruptionBudget and the Ingress are in the cluster in served API versions and mean what they meant"

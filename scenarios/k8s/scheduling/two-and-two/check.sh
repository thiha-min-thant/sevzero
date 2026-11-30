#!/usr/bin/env bash
# Grades k8s/scheduling/two-and-two. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - deleting two Pods and hoping (no constraint: the next rollout piles up
#     again)
#   - ScheduleAnyway, or a larger maxSkew
#   - a constraint whose selector does not match the Pods it is on
#   - nodeName, a nodeSelector or node affinity per zone, or two
#     Deployments, instead of a spread
#   - a constraint that is right and a rollout that ended three and one
#   - relabelling the nodes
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

: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR" || exit 2
# from_manifest FILE JSONPATH: a field of an object as its manifest has it,
# read with a client-side dry run (nothing is created).
from_manifest() {
  kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null
}
# rolled_out DEPLOY NAMESPACE: every replica runs the current pod template
# and is available. Waits up to 45 s; changes nothing.
rolled_out() {
  kubectl -n "$2" rollout status "deploy/$1" --timeout=45s >/dev/null 2>&1 || return 1
  local line want updated available total
  line=$(k -n "$2" get deploy "$1" -o jsonpath='{.spec.replicas}{"|"}{.status.updatedReplicas}{"|"}{.status.availableReplicas}{"|"}{.status.replicas}' 2>/dev/null)
  IFS='|' read -r want updated available total <<EOT
$line
EOT
  [ -n "$want" ] && [ "$updated" = "$want" ] && [ "$available" = "$want" ] && [ "$total" = "$want" ]
}
# sha256_of TEXT: the hex digest, with whichever tool the host has.
sha256_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | sha256sum)
  else
    digest=$(printf '%s' "$1" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}
# zones_of_workers: "name=zone" for every worker, sorted by name, on one line.
zones_of_workers() {
  k get nodes -l '!node-role.kubernetes.io/control-plane' --sort-by=.metadata.name \
    -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.labels.topology\.kubernetes\.io/zone}{" "}{end}' 2>/dev/null
}

T='{.spec.template.spec'

# 1. The nodes are in the zones they were in.
marks=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/zones}' 2>/dev/null)
zones=$(zones_of_workers)
if [ "${marks%%|*}" != "$SEV_NONCE" ] || [ -z "${marks##*|}" ]; then
  say_fail "namespace $NS is not the one that was there (recreated or missing)"
elif [ "$(sha256_of "$SEV_NONCE:$zones")" != "${marks##*|}" ]; then
  say_fail "the workers' zone labels were changed (now: ${zones% }); the nodes stay as they are, the Pods get spread over them"
fi

# 2. The Deployment: the deployed one, same container, four replicas, and
#    nothing that pins Pods to nodes.
line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}'"$T"'.nodeName}{"|"}'"$T"'.nodeSelector}{"|"}'"$T"'.affinity}' 2>/dev/null)
IFS='|' read -r nonce replicas pinned selector affinity <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-api is not the one that was deployed (recreated or missing); edit it in place"
else
  if [ "$replicas" != "4" ]; then
    say_fail "phoenix-api was scaled to ${replicas:-0} replicas; it runs 4"
  fi
  fields="$T"'.containers[*].image}{"|"}'"$T"'.containers[0].args}'
  reference=$(from_manifest manifests/10-phoenix-api.yaml "$fields")
  if [ -z "$reference" ]; then
    echo "check: could not read phoenix-api from the manifest" >&2
    exit 2
  fi
  if [ "$(k -n "$NS" get deploy phoenix-api -o jsonpath="$fields" 2>/dev/null)" != "$reference" ]; then
    say_fail "phoenix-api's image or arguments were changed, or a container was added; only how its Pods are spread changes"
  fi
  if [ -n "$pinned" ] || [ -n "$selector" ] || [ -n "$affinity" ]; then
    say_fail "phoenix-api's template names nodes (nodeName, nodeSelector or affinity); a spread constraint is what keeps replicas apart without naming where they go"
  fi

  # 3. The constraint that was asked for, and one only.
  constraints=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{range '"${T#\{}"'.topologySpreadConstraints[*]}{.maxSkew}{"|"}{.topologyKey}{"|"}{.whenUnsatisfiable}{"|"}{.labelSelector.matchLabels.app}{"|"}{.labelSelector.matchExpressions}{"\n"}{end}' 2>/dev/null)
  case "$constraints" in
    '') say_fail "phoenix-api's template has no topologySpreadConstraints; without one the scheduler is free to pile the replicas up again" ;;
    *'
'*) say_fail "phoenix-api's template has more than one topology spread constraint; one, over the zones, is what was asked for" ;;
    '1|topology.kubernetes.io/zone|DoNotSchedule|phoenix-api|') ;;
    '1|topology.kubernetes.io/zone|DoNotSchedule||'*'"app"'*'"phoenix-api"'*) ;;
    *'|ScheduleAnyway|'*) say_fail "the constraint says ScheduleAnyway: a replica that does not fit the rule is then placed anyway; it has to stay Pending (DoNotSchedule)" ;;
    1'|topology.kubernetes.io/zone|DoNotSchedule|'*) say_fail "the constraint's labelSelector does not select phoenix-api's Pods by app=phoenix-api; it only counts the Pods it selects" ;;
    *) say_fail "the constraint must be maxSkew 1 over topology.kubernetes.io/zone with DoNotSchedule (now, as maxSkew|topologyKey|whenUnsatisfiable|app|expressions: $constraints)" ;;
  esac
fi

# 4. It behaves: the rollout is done and the replicas stand two and two.
if [ "$fail" -eq 0 ]; then
  if ! rolled_out phoenix-api "$NS"; then
    say_fail "the rollout of phoenix-api has not finished (kubectl -n $NS rollout status deploy/phoenix-api; kubectl -n $NS get pods -o wide shows a Pending replica)"
  else
    nodes=$(k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.spec.nodeName}{"\n"}{end}' 2>/dev/null | grep '^|' | cut -d'|' -f2)
    spread=""
    for pair in $zones; do
      spread="$spread${pair#*=}:$(printf '%s\n' "$nodes" | grep -c -x "${pair%%=*}") "
    done
    if [ "$spread" != "zone-a:2 zone-b:2 " ]; then
      say_fail "phoenix-api's replicas stand ${spread% }, not two and two. A constraint is applied when a Pod is scheduled and counted the old revision's replicas during the rollout: matchLabelKeys: [pod-template-hash] makes it count each revision by itself; then roll once more (kubectl -n $NS rollout restart deploy/phoenix-api)"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-api is spread over the zones by a constraint that the scheduler enforces, and its replicas stand two and two"

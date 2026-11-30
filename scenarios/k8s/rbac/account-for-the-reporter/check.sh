#!/usr/bin/env bash
# Grades k8s/rbac/account-for-the-reporter. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - rights given to the default ServiceAccount
#   - the view or edit ClusterRole, or cluster-admin, bound to the account
#   - a ClusterRoleBinding (the rights reach every namespace)
#   - verbs or resources beyond get and list on pods
#   - phoenix-web still holding a token; either Deployment recreated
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

: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR" || exit 2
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
# from_manifest FILE JSONPATH: a field of an object as its manifest has it,
# read with a client-side dry run (nothing is created).
from_manifest() {
  kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null
}
# live_pod APP: the name of the one pod with that app label that is not being
# deleted; nothing unless there is exactly one. kubectl logs deploy/NAME may
# pick a pod that a rollout has just replaced and that has not gone yet.
live_pod() {
  local pods
  pods=$(k -n "$NS" get pods -l "app=$1" -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep '^|' | cut -d'|' -f2)
  if [ "$(printf '%s\n' "$pods" | grep -c .)" -eq 1 ]; then
    printf '%s' "$pods"
  fi
}

C='{.spec.template.spec.containers[0]'
REPORTER=system:serviceaccount:$NS:phoenix-reporter
DEFAULT=system:serviceaccount:$NS:default

# can_i ACCOUNT ARGS...: yes or no, as the API server answers for ACCOUNT.
can_i() {
  local as=$1 out
  shift
  out=$(k auth can-i "$@" --as="$as" 2>/dev/null) || true
  echo "${out:-no}"
}

for pair in phoenix-reporter:reporter phoenix-web:web; do
  name=${pair%%:*}
  line=$(k -n "$NS" get deploy "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}{.spec.template.spec.containers[*].name}{"|"}{.spec.template.spec.containers[*].image}' 2>/dev/null)
  IFS='|' read -r nonce replicas names images <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "Deployment $name is not the one that was deployed (recreated or missing); edit it in place"
    continue
  fi
  if [ "$replicas" != "1" ] || [ "$names" != "${pair##*:}" ] || [ "$images" != "quay.io/curl/curl:8.22.0" ]; then
    say_fail "$name must keep its one container with its image, and one replica (containers: ${names:-none}; images: ${images:-none}; replicas: ${replicas:-0})"
  fi
  live=$(k -n "$NS" get deploy "$name" -o jsonpath="$C"'.command[2]}' 2>/dev/null)
  reference=$(from_manifest "manifests/"*"-$name.yaml" "$C"'.command[2]}')
  if [ -z "$reference" ]; then
    echo "check: could not read the reference command of $name from the manifest" >&2
    exit 2
  fi
  if [ "$live" != "$reference" ]; then
    say_fail "the command of $name was changed; only who it runs as, and what it gets mounted, is to change"
  fi
done

# The account, and exactly what it may do.
if ! k -n "$NS" get serviceaccount phoenix-reporter >/dev/null 2>&1; then
  say_fail "there is no ServiceAccount phoenix-reporter in $NS"
fi
runs_as=$(k -n "$NS" get deploy phoenix-reporter -o jsonpath='{.spec.template.spec.serviceAccountName}' 2>/dev/null)
if [ "$runs_as" != "phoenix-reporter" ]; then
  say_fail "phoenix-reporter runs under ServiceAccount '${runs_as:-default}', not phoenix-reporter"
fi
for verb in get list; do
  if [ "$(can_i "$REPORTER" "$verb" pods -n "$NS")" != "yes" ]; then
    say_fail "the account phoenix-reporter cannot $verb pods in $NS"
  fi
done
too_much() {
  local label=$1
  shift
  if [ "$(can_i "$REPORTER" "$@")" = "yes" ]; then
    say_fail "too much: the account phoenix-reporter can $label"
  fi
}
too_much "watch pods in $NS"                 watch pods -n "$NS"
too_much "delete pods in $NS"                delete pods -n "$NS"
too_much "create pods in $NS"                create pods -n "$NS"
too_much "read pod logs in $NS"              get pods --subresource=log -n "$NS"
too_much "exec into pods in $NS"             create pods --subresource=exec -n "$NS"
too_much "list secrets in $NS"               list secrets -n "$NS"
too_much "list configmaps in $NS"            list configmaps -n "$NS"
too_much "list deployments in $NS"           list deployments.apps -n "$NS"
too_much "list pods in kube-system"          list pods -n kube-system
too_much "list pods in every namespace"      list pods --all-namespaces
too_much "do anything in $NS (wildcard)"     '*' '*' -n "$NS"
if [ "$(can_i "$DEFAULT" list pods -n "$NS")" = "yes" ] || [ "$(can_i "$DEFAULT" get pods -n "$NS")" = "yes" ]; then
  say_fail "the default ServiceAccount can read pods now: every pod in $NS without an account of its own got the reporter's rights"
fi

# It behaves: the reporter is answered, and phoenix-web holds no token.
if [ "$fail" -eq 0 ]; then
  for name in phoenix-reporter phoenix-web; do
    if ! rolled_out "$name" "$NS"; then
      say_fail "$name has not finished rolling out (kubectl -n $NS get pods)"
    fi
  done
fi
if [ "$fail" -eq 0 ]; then
  # Each from the pod that runs now, not from one a rollout is still removing.
  seen=""
  for _ in 1 2 3 4 5 6; do
    pod=$(live_pod phoenix-reporter)
    if [ -n "$pod" ]; then
      seen=$(k -n "$NS" logs "$pod" --tail=1 2>/dev/null | cut -d' ' -f2-)
    fi
    if [ "$seen" = "list pods in ledger: http 200" ]; then break; fi
    sleep 3
  done
  if [ "$seen" != "list pods in ledger: http 200" ]; then
    say_fail "phoenix-reporter is still not answered; it logs: ${seen:-nothing}"
  fi
  seen=""
  for _ in 1 2 3 4; do
    pod=$(live_pod phoenix-web)
    if [ -n "$pod" ]; then
      seen=$(k -n "$NS" logs "$pod" --tail=1 2>/dev/null | cut -d' ' -f2-)
    fi
    if [ -n "$seen" ]; then break; fi
    sleep 3
  done
  if [ "$seen" != "serving; api token absent" ]; then
    say_fail "phoenix-web's pod still has an API token mounted; it logs: ${seen:-nothing}"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-reporter reads pods under its own account and nothing more, the default account gained nothing, and phoenix-web holds no token"

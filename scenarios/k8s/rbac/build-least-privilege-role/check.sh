#!/usr/bin/env bash
# Grades k8s/rbac/build-least-privilege-role. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes;
# written for bash 3.2.
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
NS=ledger
SA=config-reader
ROLE=config-reader
BINDING=config-reader
DEPLOY=config-watcher
ACCOUNT="system:serviceaccount:$NS:$SA"
DEFAULT="system:serviceaccount:$NS:default"
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# can_i ACCOUNT ARGS...: yes or no, as the API server answers for ACCOUNT.
can_i() {
  local as=$1 out
  shift
  out=$(k auth can-i "$@" --as="$as" 2>/dev/null) || true
  echo "${out:-no}"
}

too_much() {
  local label=$1
  shift
  if [ "$(can_i "$ACCOUNT" "$@")" = "yes" ]; then
    say_fail "too much: ServiceAccount $SA can $label"
  fi
}

# rolled_out DEPLOY NAMESPACE: every replica runs the current pod template
# and is ready and available. Waits up to 45 s; changes nothing.
rolled_out() {
  kubectl -n "$2" rollout status "deploy/$1" --timeout=45s >/dev/null 2>&1 || return 1
  local line want updated ready available total
  line=$(k -n "$2" get deploy "$1" -o jsonpath='{.spec.replicas}{"|"}{.status.updatedReplicas}{"|"}{.status.readyReplicas}{"|"}{.status.availableReplicas}{"|"}{.status.replicas}' 2>/dev/null)
  IFS='|' read -r want updated ready available total <<EOT
$line
EOT
  [ "$want" = "1" ] && [ "$updated" = "1" ] && [ "$ready" = "1" ] && [ "$available" = "1" ] && [ "$total" = "1" ]
}

# 1. Collateral objects untouched.
ns_nonce=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
if [ "$ns_nonce" != "$SEV_NONCE" ]; then
  say_fail "Namespace $NS is missing or was recreated; leave it untouched"
fi

cm_line=$(k -n "$NS" get configmap app-settings -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.data.log_level}{"|"}{.data.refresh_seconds}' 2>/dev/null)
IFS='|' read -r cm_nonce cm_level cm_refresh <<EOT
$cm_line
EOT
if [ "$cm_nonce" != "$SEV_NONCE" ] || [ "$cm_level" != "info" ] || [ "$cm_refresh" != "30" ]; then
  say_fail "ConfigMap app-settings in $NS was modified, recreated, or deleted; leave it untouched"
fi

sec_line=$(k -n "$NS" get secret db-credentials -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.data.username}{"|"}{.data.password}' 2>/dev/null)
IFS='|' read -r sec_nonce sec_user sec_pass <<EOT
$sec_line
EOT
if [ "$sec_nonce" != "$SEV_NONCE" ] || [ -z "$sec_user" ] || [ -z "$sec_pass" ]; then
  say_fail "Secret db-credentials in $NS was modified, recreated, or deleted; leave it untouched"
fi

# 2. Required RBAC objects exist and are wired together.
if ! k -n "$NS" get serviceaccount "$SA" >/dev/null 2>&1; then
  say_fail "ServiceAccount $SA does not exist in namespace $NS"
fi

if ! k -n "$NS" get role "$ROLE" >/dev/null 2>&1; then
  say_fail "Role $ROLE does not exist in namespace $NS"
fi

if ! k -n "$NS" get rolebinding "$BINDING" >/dev/null 2>&1; then
  say_fail "RoleBinding $BINDING does not exist in namespace $NS"
else
  rb_line=$(k -n "$NS" get rolebinding "$BINDING" -o jsonpath='{.roleRef.kind}{"|"}{.roleRef.name}' 2>/dev/null)
  IFS='|' read -r ref_kind ref_name <<EOT
$rb_line
EOT
  if [ "$ref_kind" != "Role" ] || [ "$ref_name" != "$ROLE" ]; then
    say_fail "RoleBinding $BINDING must reference Role/$ROLE (got ${ref_kind:-none}/${ref_name:-none})"
  fi
  has_subject=$(k -n "$NS" get rolebinding "$BINDING" -o jsonpath='{range .subjects[*]}{.kind}{"|"}{.name}{"|"}{.namespace}{"\n"}{end}' 2>/dev/null \
    | awk -F'|' -v sa="$SA" -v ns="$NS" '$1 == "ServiceAccount" && $2 == sa && ($3 == ns || $3 == "") { print "yes"; exit }')
  if [ "$has_subject" != "yes" ]; then
    say_fail "RoleBinding $BINDING does not bind ServiceAccount $SA in namespace $NS"
  fi
fi

# 3. Least-privilege authorization checks via SubjectAccessReview.
for verb in get list; do
  if [ "$(can_i "$ACCOUNT" "$verb" configmaps -n "$NS")" != "yes" ]; then
    say_fail "ServiceAccount $SA cannot $verb configmaps in $NS"
  fi
done

too_much "create configmaps in $NS"               create configmaps -n "$NS"
too_much "update configmaps in $NS"               update configmaps -n "$NS"
too_much "delete configmaps in $NS"               delete configmaps -n "$NS"
too_much "patch configmaps in $NS"                patch configmaps -n "$NS"
too_much "watch configmaps in $NS"                watch configmaps -n "$NS"
too_much "get secrets in $NS"                     get secrets -n "$NS"
too_much "list secrets in $NS"                    list secrets -n "$NS"
too_much "get pods in $NS"                        get pods -n "$NS"
too_much "get configmaps in default"              get configmaps -n default
too_much "get configmaps across all namespaces"   get configmaps --all-namespaces
too_much "do anything in $NS (wildcard)"          '*' '*' -n "$NS"

if [ "$(can_i "$DEFAULT" get configmaps -n "$NS")" = "yes" ] || [ "$(can_i "$DEFAULT" list configmaps -n "$NS")" = "yes" ]; then
  say_fail "the default ServiceAccount in $NS can read configmaps; bind permissions only to $SA"
fi

# 4. Deployment config-watcher uses config-reader with token mounted and is 1/1 Ready.
if ! k -n "$NS" get deploy "$DEPLOY" >/dev/null 2>&1; then
  say_fail "Deployment $DEPLOY does not exist in namespace $NS"
else
  dep_line=$(k -n "$NS" get deploy "$DEPLOY" -o jsonpath='{.spec.replicas}{"|"}{.spec.template.spec.serviceAccountName}{"|"}{.spec.template.spec.automountServiceAccountToken}' 2>/dev/null)
  IFS='|' read -r replicas dep_sa pod_automount <<EOT
$dep_line
EOT
  if [ "$replicas" != "1" ]; then
    say_fail "Deployment $DEPLOY has replicas=${replicas:-0}, expected 1"
  fi
  if [ "$dep_sa" != "$SA" ]; then
    say_fail "Deployment $DEPLOY uses serviceAccountName '${dep_sa:-default}', expected $SA"
  fi
  sa_automount=$(k -n "$NS" get serviceaccount "$SA" -o jsonpath='{.automountServiceAccountToken}' 2>/dev/null)
  if [ "$pod_automount" = "false" ] || { [ -z "$pod_automount" ] && [ "$sa_automount" = "false" ]; }; then
    say_fail "Deployment $DEPLOY disables automountServiceAccountToken; it must be true"
  fi
  if ! rolled_out "$DEPLOY" "$NS"; then
    say_fail "Deployment $DEPLOY is not 1/1 Ready (kubectl -n $NS get pods)"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: config-reader has least-privilege get/list on configmaps in ledger only, config-watcher runs 1/1 Ready under config-reader, and collateral objects are intact"

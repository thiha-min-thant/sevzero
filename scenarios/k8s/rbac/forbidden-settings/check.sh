#!/usr/bin/env bash
# Grades k8s/rbac/forbidden-settings. Exit 0 pass, 1 fail.
# Passes only when the pod reads its ConfigMap through the API with a
# ServiceAccount that can do that and nothing more.
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

NS=ledger
SA=phoenix-api
CM=ledger-settings
AS="system:serviceaccount:$NS:$SA"

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# can_i prints yes or no for the ServiceAccount, never failing the script.
can_i() {
  local out
  out=$(kubectl auth can-i "$@" --as="$AS" 2>/dev/null) || true
  echo "${out:-no}"
}

# 1. The application was not changed to sidestep the problem.
sa=$(kubectl -n "$NS" get deploy phoenix-api -o jsonpath='{.spec.template.spec.serviceAccountName}' 2>/dev/null)
if [ "$sa" != "$SA" ]; then
  say_fail "phoenix-api now runs as ServiceAccount '${sa:-default}'; fix the permissions of $SA instead"
fi

# 2. The ServiceAccount can read exactly the one ConfigMap it needs.
if [ "$(can_i get "configmaps/$CM" -n "$NS")" != "yes" ]; then
  say_fail "$AS still cannot get configmaps/$CM in $NS"
fi

# 3. ... and nothing beyond that.
check_denied() {
  local label=$1
  shift
  if [ "$(can_i "$@")" = "yes" ]; then
    say_fail "too much access: $AS can $label"
  fi
}
check_denied "list configmaps in $NS"               list configmaps -n "$NS"
check_denied "watch configmaps in $NS"              watch configmaps -n "$NS"
check_denied "create configmaps in $NS"             create configmaps -n "$NS"
check_denied "update configmaps/$CM"                update "configmaps/$CM" -n "$NS"
check_denied "patch configmaps/$CM"                 patch "configmaps/$CM" -n "$NS"
check_denied "delete configmaps/$CM"                delete "configmaps/$CM" -n "$NS"
check_denied "get configmaps/ledger-metrics"        get configmaps/ledger-metrics -n "$NS"
check_denied "get configmaps/$CM in kube-system"    get "configmaps/$CM" -n kube-system
check_denied "get configmaps in every namespace"    get configmaps --all-namespaces
check_denied "get secrets in $NS"                   get secrets -n "$NS"
check_denied "get pods in $NS"                      get pods -n "$NS"
check_denied "list nodes"                           list nodes
check_denied "do anything (wildcard)"               '*' '*' -n "$NS"

# 4. No cluster-scoped binding was used to get there. ($n is a Go template
#    variable, not a shell one.)
# shellcheck disable=SC2016
bound=$(kubectl get clusterrolebindings -o go-template='{{range .items}}{{$n := .metadata.name}}{{if .subjects}}{{range .subjects}}{{if and (eq .kind "ServiceAccount") (eq .name "'"$SA"'") (eq .namespace "'"$NS"'")}}{{$n}} {{end}}{{end}}{{end}}{{end}}' 2>/dev/null)
if [ -n "${bound// /}" ]; then
  say_fail "$AS is bound at cluster scope by: $bound"
fi

# 5. With the permissions right, the pod must actually use them.
if [ "$fail" -eq 0 ]; then
  if ! kubectl -n "$NS" wait --for=condition=Ready pod -l app=phoenix-api --timeout=60s >/dev/null 2>&1; then
    say_fail "the phoenix-api pod is still not Ready"
    kubectl -n "$NS" get pods -l app=phoenix-api 2>/dev/null || true
  fi
  if ! kubectl -n "$NS" logs deploy/phoenix-api --tail=3 2>/dev/null | grep "settings loaded from ConfigMap $CM" >/dev/null; then
    say_fail "phoenix-api has not loaded its settings through the API; latest log lines:"
    kubectl -n "$NS" logs deploy/phoenix-api --tail=3 2>/dev/null || true
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-api reads $CM with get on that ConfigMap only"

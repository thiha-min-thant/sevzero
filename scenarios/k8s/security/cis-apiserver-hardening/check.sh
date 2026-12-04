#!/usr/bin/env bash
# Grades k8s/security/cis-apiserver-hardening. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - deleting wren-anon-leak only (anonymous requests get 403 instead of 401)
#   - setting --anonymous-auth=false without removing ClusterRoleBinding wren-anon-leak
#   - deleting --profiling=true instead of explicitly setting --profiling=false
#   - weakening --authorization-mode (e.g. adding AlwaysAllow or dropping Node/RBAC)
#   - dropping NodeRestriction admission plugin
#   - editing wren-audit-probe, phoenix-api, ledger-config, or ledger-db-creds
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR" || exit 2
NS=ledger
WREN_NS=wren
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
sar_allowed() {
  local out
  out=$(k create -f "$1" -o jsonpath='{.status.allowed}' 2>/dev/null) || true
  echo "${out:-error}"
}
untouched() {
  local name=$1 ns=$2 want=$3 line nonce gen rep avail
  line=$(k -n "$ns" get deploy "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}{"|"}{.status.availableReplicas}' 2>/dev/null)
  IFS='|' read -r nonce gen rep avail <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "Deployment $name in $ns is not the one that was deployed (recreated or missing); leave it untouched"
  elif [ "$gen" != "2" ]; then
    say_fail "Deployment $name in $ns was edited after it was deployed (generation ${gen:-unset}); leave it untouched"
  elif [ "$rep" != "$want" ] || [ "$avail" != "$want" ]; then
    say_fail "Deployment $name in $ns is not running $want available replica(s) (spec=${rep:-0}, available=${avail:-0})"
  fi
}

NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
if [ -z "$NODE" ]; then
  echo "check: could not read the node's name" >&2
  exit 2
fi
APISERVER="kube-apiserver-$NODE"

# 1. Collateral intact: namespaces, phoenix-api, ledger-config, ledger-db-creds,
#    and wren-audit-probe.
ns_nonce=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
if [ "$ns_nonce" != "$SEV_NONCE" ]; then
  say_fail "namespace $NS is missing or recreated; leave it untouched"
fi

wren_line=$(k get namespace "$WREN_NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.labels.ledger\.internal/platform}{"|"}{.metadata.creationTimestamp}' 2>/dev/null)
IFS='|' read -r wren_nonce wren_label wren_ts <<EOT
$wren_line
EOT
api_ts=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)
if [ "$wren_nonce" != "$SEV_NONCE" ] || [ "$wren_label" != "wren" ]; then
  say_fail "namespace $WREN_NS is missing or recreated; leave it untouched"
elif [ -n "$wren_ts" ] && [ -n "$api_ts" ] && [[ "$wren_ts" > "$api_ts" ]]; then
  say_fail "namespace $WREN_NS was recreated after phoenix-api was deployed"
fi

untouched phoenix-api "$NS" 1
untouched wren-audit-probe "$WREN_NS" 1

svc_nonce=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
if [ "$svc_nonce" != "$SEV_NONCE" ]; then
  say_fail "Service phoenix-api in $NS is missing or recreated; leave it untouched"
fi
cm_nonce=$(k -n "$NS" get configmap ledger-config -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
if [ "$cm_nonce" != "$SEV_NONCE" ]; then
  say_fail "ConfigMap ledger-config in $NS is missing or recreated; leave it untouched"
fi
sec_nonce=$(k -n "$NS" get secret ledger-db-creds -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
if [ "$sec_nonce" != "$SEV_NONCE" ]; then
  say_fail "Secret ledger-db-creds in $NS is missing or recreated; leave it untouched"
fi

# 2. kube-apiserver mirror pod is ready and hardened per CIS benchmarks.
apiservers=$(k get pods -A -l component=kube-apiserver -o jsonpath='{range .items[*]}{.metadata.namespace}{"/"}{.metadata.name}{"\n"}{end}' 2>/dev/null)
if [ "$apiservers" != "kube-system/$APISERVER" ]; then
  say_fail "expected exactly one kube-apiserver pod, kube-system/$APISERVER; found: $(printf '%s' "$apiservers" | tr '\n' ' ')"
fi

api_status=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
  api_status=$(k -n kube-system get pod "$APISERVER" -o jsonpath='{.status.containerStatuses[0].ready}{"|"}{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null) || true
  case "$api_status" in
    'true|'*) break ;;
    *'|CrashLoopBackOff') break ;;
  esac
  sleep 3
done
case "$api_status" in
  'true|'*) ;;
  *'|CrashLoopBackOff') say_fail "kube-apiserver ($APISERVER) is in CrashLoopBackOff; inspect /etc/kubernetes/manifests/kube-apiserver.yaml" ;;
  *) say_fail "kube-apiserver ($APISERVER) is not ready yet" ;;
esac

flags=$(k -n kube-system get pod "$APISERVER" -o jsonpath='{.spec.containers[0].command}' 2>/dev/null)

# 2a. Anonymous auth disabled (--anonymous-auth=false) or scoped via
#     --authentication-config (and never --anonymous-auth=true).
case "$flags" in
  *'"--anonymous-auth=true"'*)
    say_fail "kube-apiserver still enables anonymous authentication (--anonymous-auth=true); set --anonymous-auth=false (or a scoped --authentication-config)"
    ;;
  *'"--anonymous-auth=false"'*|*'"--authentication-config='*)
    ;;
  *)
    say_fail "kube-apiserver omits --anonymous-auth=false (the default is true); explicitly set --anonymous-auth=false or a scoped --authentication-config"
    ;;
esac

# 2b. Profiling explicitly disabled (default is true).
case "$flags" in
  *'"--profiling=true"'*)
    say_fail "kube-apiserver still enables profiling (--profiling=true); set --profiling=false"
    ;;
  *'"--profiling=false"'*)
    ;;
  *)
    say_fail "kube-apiserver omits --profiling=false (the default is true); explicitly set --profiling=false"
    ;;
esac

# 2c. Authorization mode includes Node and RBAC without AlwaysAllow.
authz_mode=$(printf '%s\n' "$flags" | sed -n 's/.*"--authorization-mode=\([^"]*\)".*/\1/p')
if [ -z "$authz_mode" ]; then
  say_fail "kube-apiserver is missing --authorization-mode=Node,RBAC"
else
  case ",$authz_mode," in
    *,AlwaysAllow,*)
      say_fail "kube-apiserver --authorization-mode ($authz_mode) includes AlwaysAllow; restrict to Node,RBAC"
      ;;
  esac
  case ",$authz_mode," in
    *,Node,*) ;;
    *) say_fail "kube-apiserver --authorization-mode ($authz_mode) is missing Node" ;;
  esac
  case ",$authz_mode," in
    *,RBAC,*) ;;
    *) say_fail "kube-apiserver --authorization-mode ($authz_mode) is missing RBAC" ;;
  esac
fi

# 2d. NodeRestriction admission plugin must remain enabled.
admission=$(printf '%s\n' "$flags" | sed -n 's/.*"--enable-admission-plugins=\([^"]*\)".*/\1/p')
case ",$admission," in
  *,NodeRestriction,*) ;;
  *) say_fail "kube-apiserver --enable-admission-plugins (${admission:-unset}) must include NodeRestriction" ;;
esac

# 3. RBAC: system:anonymous and system:unauthenticated have no access to ledger
#    (checked via non-persisted SubjectAccessReview as admin) and no custom
#    bindings grant them privileges.
check_denied() {
  local label=$1 probe=$2 ans
  ans=$(sar_allowed "$probe")
  if [ "$ans" = "true" ]; then
    say_fail "too much anonymous access: $label"
  elif [ "$ans" != "false" ]; then
    say_fail "could not evaluate SubjectAccessReview for $label (got: $ans)"
  fi
}
check_denied "system:anonymous can list configmaps in $NS" probes/sar-anon-list-cm.yaml
check_denied "system:anonymous can get configmaps in $NS"  probes/sar-anon-get-cm.yaml
check_denied "system:anonymous can list secrets in $NS"    probes/sar-anon-list-secrets.yaml
check_denied "system:anonymous can get secrets in $NS"     probes/sar-anon-get-secrets.yaml

bad_crbs=""
crb_lines=$(k get clusterrolebindings -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{range .subjects[*]}{.kind}{":"}{.name}{","}{end}{"\n"}{end}' 2>/dev/null)
while IFS='|' read -r crb_name crb_subs; do
  [ -n "$crb_name" ] || continue
  case ",$crb_subs" in
    *,User:system:anonymous,*)
      bad_crbs="${bad_crbs}${crb_name} "
      ;;
    *,Group:system:unauthenticated,*)
      case "$crb_name" in
        system:public-info-viewer|system:discovery|system:basic-user) ;;
        *) bad_crbs="${bad_crbs}${crb_name} " ;;
      esac
      ;;
  esac
done <<EOT
$crb_lines
EOT
if [ -n "${bad_crbs// /}" ]; then
  say_fail "ClusterRoleBinding(s) still bind system:anonymous or system:unauthenticated: ${bad_crbs% }"
fi

bad_rbs=""
rb_lines=$(k -n "$NS" get rolebindings -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{range .subjects[*]}{.kind}{":"}{.name}{","}{end}{"\n"}{end}' 2>/dev/null)
while IFS='|' read -r rb_name rb_subs; do
  [ -n "$rb_name" ] || continue
  case ",$rb_subs" in
    *,User:system:anonymous,*|*,Group:system:unauthenticated,*)
      bad_rbs="${bad_rbs}${rb_name} "
      ;;
  esac
done <<EOT
$rb_lines
EOT
if [ -n "${bad_rbs// /}" ]; then
  say_fail "RoleBinding(s) in $NS still bind system:anonymous or system:unauthenticated: ${bad_rbs% }"
fi

# 4. Live behavioral verification: wren-audit-probe gets HTTP 401 on both
#    unauthenticated API requests.
probe_lines=$(k -n "$WREN_NS" get pods -l app=wren-audit-probe -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"|"}{.status.phase}{"|"}{.metadata.ownerReferences[?(@.controller==true)].kind}{"/"}{.metadata.ownerReferences[?(@.controller==true)].name}{"\n"}{end}' 2>/dev/null | grep '^|' || true)
probe_count=$(printf '%s\n' "$probe_lines" | grep -c .) || true
probe_pod=""
if [ "$probe_count" -ne 1 ]; then
  say_fail "expected exactly 1 running wren-audit-probe pod in $WREN_NS (found $probe_count); do not add or remove pods there"
else
  IFS='|' read -r _ probe_name probe_phase probe_owner <<EOT
$probe_lines
EOT
  case "$probe_phase|$probe_owner" in
    Running'|ReplicaSet/wren-audit-probe-'*) probe_pod=$probe_name ;;
    *) say_fail "wren-audit-probe pod $probe_name is not a Running ReplicaSet-owned pod (phase=${probe_phase:-unset}, owner=${probe_owner:-none})" ;;
  esac
fi

if [ -n "$probe_pod" ]; then
  last=""
  got_401=0
  for _ in 1 2 3 4 5 6 7 8; do
    last=$(k -n "$WREN_NS" logs "$probe_pod" --tail=1 2>/dev/null) || true
    case "$last" in
      *'unauth_configmaps=401 unauth_secrets=401')
        got_401=1
        break
        ;;
    esac
    sleep 3
  done
  if [ "$got_401" -ne 1 ]; then
    case "$last" in
      *'unauth_configmaps=403'*|*'unauth_secrets=403'*)
        say_fail "wren-audit-probe receives HTTP 403 Forbidden instead of 401 Unauthorized (latest: ${last:-empty}); disable anonymous authentication on kube-apiserver"
        ;;
      *'unauth_configmaps=200'*|*'unauth_secrets=200'*)
        say_fail "wren-audit-probe still receives HTTP 200 on unauthenticated ledger API requests (latest: ${last:-empty})"
        ;;
      *)
        say_fail "wren-audit-probe has not logged unauth_configmaps=401 unauth_secrets=401 (latest: ${last:-empty})"
        ;;
    esac
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: kube-apiserver disables anonymous API access and profiling, retains Node,RBAC and NodeRestriction, anonymous RBAC bindings are removed, and wren-audit-probe receives HTTP 401"

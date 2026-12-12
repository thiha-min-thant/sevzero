#!/usr/bin/env bash
# Grades k8s/security/fix-restricted-pod. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects:
#   - relaxing or removing pod-security.kubernetes.io/{enforce,warn,audit} on ledger
#   - deleting and recreating Deployment phoenix-api
#   - changing image, args, or removing readinessProbe on phoenix-api
#   - editing or recreating Service phoenix-api or Deployment phoenix-web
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
hash_uid() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$1" "$SEV_NONCE" | sha256sum)
  else
    digest=$(printf '%s:%s' "$1" "$SEV_NONCE" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}
rolled_out() {
  kubectl -n "$2" rollout status "deploy/$1" --timeout=45s >/dev/null 2>&1 || return 1
  local line want updated available total
  line=$(k -n "$2" get deploy "$1" -o jsonpath='{.spec.replicas}{"|"}{.status.updatedReplicas}{"|"}{.status.availableReplicas}{"|"}{.status.replicas}' 2>/dev/null || true)
  IFS='|' read -r want updated available total <<EOT
$line
EOT
  [ -n "$want" ] && [ "$updated" = "$want" ] && [ "$available" = "$want" ] && [ "$total" = "$want" ]
}
live_pod() {
  local pods
  pods=$(k -n "$NS" get pods -l "app=$1" -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep '^|' | cut -d'|' -f2)
  if [ "$(printf '%s\n' "$pods" | grep -c .)" -eq 1 ]; then
    printf '%s' "$pods"
  fi
}

# 1. Namespace PSS labels and setup annotations intact.
ns_info=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/api-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/svc-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/web-uid-hash}{"|"}{.metadata.labels.pod-security\.kubernetes\.io/enforce}{"|"}{.metadata.labels.pod-security\.kubernetes\.io/warn}{"|"}{.metadata.labels.pod-security\.kubernetes\.io/audit}' 2>/dev/null || true)
IFS='|' read -r want_api_hash want_svc_hash want_web_hash pss_enforce pss_warn pss_audit <<EOT
$ns_info
EOT
if [ -z "$want_api_hash" ] || [ -z "$want_svc_hash" ] || [ -z "$want_web_hash" ]; then
  say_fail "namespace $NS is missing setup annotations (recreated or altered); start the scenario again"
fi
if [ "$pss_enforce" != "restricted" ] || [ "$pss_warn" != "restricted" ] || [ "$pss_audit" != "restricted" ]; then
  say_fail "namespace $NS Pod Security labels were relaxed (enforce=${pss_enforce:-unset}, warn=${pss_warn:-unset}, audit=${pss_audit:-unset}); all three must stay restricted"
fi

# 2. Collateral: phoenix-web and Service phoenix-api must stay untouched.
web_line=$(k -n "$NS" get deploy phoenix-web -o jsonpath='{.metadata.uid}{"|"}{.metadata.generation}{"|"}{.spec.replicas}' 2>/dev/null || true)
IFS='|' read -r web_uid web_gen web_reps <<EOT
$web_line
EOT
if [ -z "$web_uid" ] || [ "$(hash_uid "$web_uid")" != "$want_web_hash" ]; then
  say_fail "Deployment phoenix-web was recreated or deleted; leave it untouched"
elif [ "$web_gen" != "1" ] || [ "$web_reps" != "1" ]; then
  say_fail "Deployment phoenix-web was modified (generation ${web_gen:-unset}, replicas ${web_reps:-0}); leave it untouched"
fi

svc_line=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.uid}{"|"}{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null || true)
IFS='|' read -r svc_uid svc_type svc_sel svc_ports <<EOT
$svc_line
EOT
if [ -z "$svc_uid" ] || [ "$(hash_uid "$svc_uid")" != "$want_svc_hash" ]; then
  say_fail "Service phoenix-api was recreated or deleted; leave it untouched"
elif [ "$svc_type|$svc_sel|$svc_ports" != 'ClusterIP|{"app":"phoenix-api"}|8080' ]; then
  say_fail "Service phoenix-api was modified (now: $svc_type|$svc_sel|$svc_ports); leave it untouched"
fi

# 3. Deployment phoenix-api edited in place with restricted securityContext,
#    original image, args, and readinessProbe intact.
api_line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.uid}{"|"}{.spec.replicas}{"|"}{.spec.template.spec.containers[*].name}{"|"}{.spec.template.spec.containers[*].image}{"|"}{.spec.template.spec.containers[0].args[*]}{"|"}{.spec.template.spec.containers[0].readinessProbe.httpGet.path}' 2>/dev/null || true)
IFS='|' read -r api_uid api_reps api_cname api_img api_args api_probe <<EOT
$api_line
EOT
if [ -z "$api_uid" ] || [ "$(hash_uid "$api_uid")" != "$want_api_hash" ]; then
  say_fail "Deployment phoenix-api was recreated or deleted; edit it in place"
fi
if [ "$api_reps" != "1" ] || [ "$api_cname" != "server" ] || [ "$api_img" != "registry.k8s.io/e2e-test-images/agnhost:2.57" ] || [ "$api_args" != "netexec --http-port=8080" ]; then
  say_fail "Deployment phoenix-api replicas, container, image, or args changed (replicas=${api_reps:-0}, name=${api_cname:-none}, image=${api_img:-none}, args=${api_args:-none})"
fi
if [ "$api_probe" != "/healthz" ]; then
  say_fail "Deployment phoenix-api readinessProbe path was changed or removed (now: ${api_probe:-none})"
fi

sec_line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.spec.template.spec.securityContext.runAsNonRoot}{"|"}{.spec.template.spec.containers[0].securityContext.runAsNonRoot}{"|"}{.spec.template.spec.securityContext.seccompProfile.type}{"|"}{.spec.template.spec.containers[0].securityContext.seccompProfile.type}{"|"}{.spec.template.spec.containers[0].securityContext.allowPrivilegeEscalation}{"|"}{.spec.template.spec.containers[0].securityContext.capabilities.drop}' 2>/dev/null || true)
IFS='|' read -r pod_nonroot c_nonroot pod_seccomp c_seccomp c_ape c_drop <<EOT
$sec_line
EOT
if [ "$pod_nonroot" != "true" ] && [ "$c_nonroot" != "true" ]; then
  say_fail "Deployment phoenix-api does not set runAsNonRoot: true on pod or container securityContext"
fi
if [ "$pod_seccomp" != "RuntimeDefault" ] && [ "$c_seccomp" != "RuntimeDefault" ]; then
  say_fail "Deployment phoenix-api does not set seccompProfile.type: RuntimeDefault on pod or container securityContext"
fi
if [ "$c_ape" != "false" ]; then
  say_fail "Deployment phoenix-api container server does not set allowPrivilegeEscalation: false"
fi
case "$c_drop" in
  *'"ALL"'*) ;;
  *) say_fail "Deployment phoenix-api container server does not drop ALL capabilities (now: ${c_drop:-none})" ;;
esac

# 4. Rollout complete, pod Running & Ready with zero restarts, and live traffic
#    succeeds from phoenix-web.
if ! rolled_out phoenix-api "$NS"; then
  say_fail "Deployment phoenix-api has not finished rolling out cleanly (kubectl -n $NS get pods; kubectl -n $NS describe rs -l app=phoenix-api)"
else
  pod=$(live_pod phoenix-api)
  if [ -z "$pod" ]; then
    say_fail "expected exactly one live phoenix-api pod"
  else
    pstate=$(k -n "$NS" get pod "$pod" -o jsonpath='{.status.phase}{"|"}{.status.containerStatuses[0].ready}{"|"}{.status.containerStatuses[0].restartCount}' 2>/dev/null || true)
    IFS='|' read -r p_phase p_ready p_restarts <<EOT
$pstate
EOT
    if [ "$p_phase" != "Running" ] || [ "$p_ready" != "true" ] || [ "${p_restarts:-1}" != "0" ]; then
      say_fail "pod $pod is not healthy (phase=${p_phase:-none}, ready=${p_ready:-false}, restarts=${p_restarts:-?})"
    fi
  fi
fi

if [ "$fail" -eq 0 ]; then
  last=""
  ok=0
  for _ in $(seq 1 15); do
    last=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)
    case "$last" in
      *' api=ok(phoenix-api-'*')') ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    say_fail "phoenix-web is not getting HTTP 200 from phoenix-api (latest: ${last:-none})"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-api complies with restricted Pod Security Admission, runs cleanly, and serves phoenix-web"

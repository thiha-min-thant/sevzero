#!/usr/bin/env bash
# Grades k8s/workloads/fix-container-entrypoint. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects:
#   - deleting and recreating Deployment phoenix-batch
#   - changing the container image, removing env vars, or removing securityContext
#   - replacing the container with a fake HTTP server or sleep loop
#   - editing or recreating Service phoenix-batch or Deployment phoenix-web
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

ns_hashes=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/batch-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/svc-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/web-uid-hash}' 2>/dev/null || true)
IFS='|' read -r want_batch_hash want_svc_hash want_web_hash <<EOT
$ns_hashes
EOT
if [ -z "$want_batch_hash" ] || [ -z "$want_svc_hash" ] || [ -z "$want_web_hash" ]; then
  say_fail "namespace $NS is missing setup annotations (recreated or altered); start the scenario again"
fi

# 1. Collateral: phoenix-web and Service phoenix-batch must stay untouched.
web_line=$(k -n "$NS" get deploy phoenix-web -o jsonpath='{.metadata.uid}{"|"}{.metadata.generation}{"|"}{.spec.replicas}' 2>/dev/null || true)
IFS='|' read -r web_uid web_gen web_reps <<EOT
$web_line
EOT
if [ -z "$web_uid" ] || [ "$(hash_uid "$web_uid")" != "$want_web_hash" ]; then
  say_fail "Deployment phoenix-web was recreated or deleted; leave it untouched"
elif [ "$web_gen" != "1" ] || [ "$web_reps" != "1" ]; then
  say_fail "Deployment phoenix-web was modified (generation ${web_gen:-unset}, replicas ${web_reps:-0}); leave it untouched"
fi

svc_line=$(k -n "$NS" get svc phoenix-batch -o jsonpath='{.metadata.uid}{"|"}{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null || true)
IFS='|' read -r svc_uid svc_type svc_sel svc_ports <<EOT
$svc_line
EOT
if [ -z "$svc_uid" ] || [ "$(hash_uid "$svc_uid")" != "$want_svc_hash" ]; then
  say_fail "Service phoenix-batch was recreated or deleted; leave it untouched"
elif [ "$svc_type|$svc_sel|$svc_ports" != 'ClusterIP|{"app":"phoenix-batch"}|8080' ]; then
  say_fail "Service phoenix-batch was modified (now: $svc_type|$svc_sel|$svc_ports); leave it untouched"
fi

# 2. Deployment phoenix-batch edited in place with image, env, probe, and
#    securityContext intact.
batch_line=$(k -n "$NS" get deploy phoenix-batch -o jsonpath='{.metadata.uid}{"|"}{.spec.replicas}{"|"}{.spec.template.spec.containers[*].name}{"|"}{.spec.template.spec.containers[*].image}{"|"}{.spec.template.spec.containers[0].readinessProbe.httpGet.path}{"|"}{.spec.template.spec.securityContext.runAsNonRoot}{"|"}{.spec.template.spec.containers[0].securityContext.allowPrivilegeEscalation}' 2>/dev/null || true)
IFS='|' read -r batch_uid batch_reps batch_cname batch_img batch_probe batch_nonroot batch_ape <<EOT
$batch_line
EOT
if [ -z "$batch_uid" ] || [ "$(hash_uid "$batch_uid")" != "$want_batch_hash" ]; then
  say_fail "Deployment phoenix-batch was recreated or deleted; edit it in place"
fi
if [ "$batch_reps" != "1" ] || [ "$batch_cname" != "batch" ] || [ "$batch_img" != "registry.k8s.io/e2e-test-images/agnhost:2.57" ]; then
  say_fail "Deployment phoenix-batch replicas, container name, or image changed (replicas=${batch_reps:-0}, name=${batch_cname:-none}, image=${batch_img:-none})"
fi
if [ "$batch_probe" != "/healthz" ]; then
  say_fail "Deployment phoenix-batch readinessProbe path was changed or removed (now: ${batch_probe:-none})"
fi
if [ "$batch_nonroot" != "true" ] || [ "$batch_ape" != "false" ]; then
  say_fail "Deployment phoenix-batch securityContext was weakened (runAsNonRoot=${batch_nonroot:-unset}, allowPrivilegeEscalation=${batch_ape:-unset})"
fi

env_dump=$(k -n "$NS" get deploy phoenix-batch -o jsonpath='{range .spec.template.spec.containers[0].env[*]}{.name}={.value}{"\n"}{end}' 2>/dev/null || true)
if ! printf '%s\n' "$env_dump" | grep '^LEDGER_ENV=production$' >/dev/null; then
  say_fail "Deployment phoenix-batch is missing required env var LEDGER_ENV=production"
fi
if ! printf '%s\n' "$env_dump" | grep '^LEDGER_BATCH_QUEUE=settlements$' >/dev/null; then
  say_fail "Deployment phoenix-batch is missing required env var LEDGER_BATCH_QUEUE=settlements"
fi

# 3. Rollout complete, pod Running and Ready with zero restarts, and live
#    traffic succeeds from phoenix-web.
if ! rolled_out phoenix-batch "$NS"; then
  say_fail "Deployment phoenix-batch has not finished rolling out cleanly (kubectl -n $NS get pods; kubectl -n $NS logs deploy/phoenix-batch)"
else
  pod=$(live_pod phoenix-batch)
  if [ -z "$pod" ]; then
    say_fail "expected exactly one live phoenix-batch pod"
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
      *' batch=ok(phoenix-batch-'*')') ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    say_fail "phoenix-web is not getting HTTP 200 from phoenix-batch (latest: ${last:-none})"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-batch entrypoint override is fixed, pod is Running and Ready, and phoenix-web receives HTTP 200"

#!/usr/bin/env bash
# Grades k8s/security/sandboxed-runtime-class. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - RuntimeClass with wrong handler (e.g. runc) or missing RuntimeClass
#   - RuntimeClass missing scheduling.nodeSelector or scheduling.tolerations
#   - RuntimeClass with wildcard empty-key toleration
#   - hardcoding nodeSelector, tolerations, affinity, or nodeName directly on
#     Deployment phoenix-untrusted to bypass RuntimeClass scheduling
#   - removing the taint or moving runtime=sandboxed label to the other worker
#   - recreating phoenix-untrusted, changing its image/command/securityContext,
#     or editing/moving phoenix-api
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR" || exit 2
NS=ledger
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
sha256_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | sha256sum)
  else
    digest=$(printf '%s' "$1" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}
from_manifest() {
  kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null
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
rolled_out() {
  kubectl -n "$2" rollout status "deploy/$1" --timeout=45s >/dev/null 2>&1 || return 1
  local line want updated available total
  line=$(k -n "$2" get deploy "$1" -o jsonpath='{.spec.replicas}{"|"}{.status.updatedReplicas}{"|"}{.status.availableReplicas}{"|"}{.status.replicas}' 2>/dev/null)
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

# Resolve the sandbox node (-worker2) and general worker from setup's hash on
# namespace ledger so moving labels/taints cannot move the target.
marks=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/sandbox-node}' 2>/dev/null)
SANDBOX_NODE=""
GENERAL_NODE=""
while read -r node; do
  [ -n "$node" ] || continue
  if [ "$(sha256_of "$SEV_NONCE:$node")" = "${marks##*|}" ]; then
    SANDBOX_NODE=$node
  else
    GENERAL_NODE=$node
  fi
done <<EOT
$(k get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
EOT
if [ "${marks%%|*}" != "$SEV_NONCE" ] || [ -z "$SANDBOX_NODE" ] || [ -z "$GENERAL_NODE" ]; then
  echo "FAIL: namespace $NS or a worker node is not the one setup created (recreated or missing); start the scenario again"
  exit 1
fi

# 1. Node layout intact: -worker2 keeps label runtime=sandboxed and taint
#    runtime=sandboxed:NoSchedule; no other node has runtime=sandboxed.
taint=$(k get node "$SANDBOX_NODE" -o jsonpath='{.spec.taints[?(@.key=="runtime")].value}{"/"}{.spec.taints[?(@.key=="runtime")].effect}' 2>/dev/null)
if [ "$taint" != "sandboxed/NoSchedule" ]; then
  say_fail "node $SANDBOX_NODE no longer carries the taint runtime=sandboxed:NoSchedule (found: ${taint:-/}); keep the node tainted and let RuntimeClass tolerate it"
fi
labeled=$(k get nodes -l runtime=sandboxed -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)
other_lbl=$(k get node "$GENERAL_NODE" -o jsonpath='{.metadata.labels.runtime}' 2>/dev/null)
if [ "$labeled" != "$SANDBOX_NODE" ] || [ -n "$other_lbl" ]; then
  say_fail "node runtime labels were changed (runtime=sandboxed on: ${labeled:-none}; $GENERAL_NODE runtime=${other_lbl:-unset}); leave node labels untouched"
fi

# 2. Collateral: phoenix-api untouched and still off the sandbox node.
untouched phoenix-api "$NS" 1
if k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' 2>/dev/null | grep -x "$SANDBOX_NODE" >/dev/null; then
  say_fail "a phoenix-api pod runs on sandbox node $SANDBOX_NODE; keep non-sandbox workloads off it"
fi

# 3. Cluster-scoped RuntimeClass wren-sandbox.
if ! k get runtimeclass wren-sandbox >/dev/null 2>&1; then
  say_fail "there is no cluster-scoped RuntimeClass wren-sandbox"
else
  rc_handler=$(k get runtimeclass wren-sandbox -o jsonpath='{.handler}' 2>/dev/null)
  rc_ns=$(k get runtimeclass wren-sandbox -o jsonpath='{.scheduling.nodeSelector}' 2>/dev/null)
  rc_tols=$(k get runtimeclass wren-sandbox -o jsonpath='{range .scheduling.tolerations[*]}{.key}|{.operator}|{.value}|{.effect}{"\n"}{end}' 2>/dev/null)

  if [ "$rc_handler" != "wren-sandbox" ]; then
    say_fail "RuntimeClass wren-sandbox handler must be wren-sandbox (now: ${rc_handler:-unset})"
  fi
  if [ "$rc_ns" != '{"runtime":"sandboxed"}' ]; then
    say_fail "RuntimeClass wren-sandbox scheduling.nodeSelector must be {\"runtime\":\"sandboxed\"} (now: ${rc_ns:-unset})"
  fi

  has_exact_tol=0
  has_wildcard_tol=0
  bad_tol=""
  while IFS='|' read -r tkey top tval teff; do
    [ -n "$tkey" ] || [ -n "$top" ] || [ -n "$tval" ] || [ -n "$teff" ] || continue
    if [ -z "$tkey" ]; then
      has_wildcard_tol=1
    elif [ "$tkey" = "runtime" ] && { [ "$top" = "Equal" ] || [ -z "$top" ]; } && [ "$tval" = "sandboxed" ] && [ "$teff" = "NoSchedule" ]; then
      has_exact_tol=1
    else
      bad_tol="$bad_tol ${tkey}:${top}:${tval}:${teff}"
    fi
  done <<EOT
$rc_tols
EOT
  if [ "$has_wildcard_tol" -ne 0 ]; then
    say_fail "RuntimeClass wren-sandbox has a wildcard toleration without a key; tolerate only runtime=sandboxed:NoSchedule"
  elif [ -n "$bad_tol" ]; then
    say_fail "RuntimeClass wren-sandbox has unexpected toleration(s) (${bad_tol# }); tolerate only runtime=sandboxed:NoSchedule"
  elif [ "$has_exact_tol" -ne 1 ]; then
    say_fail "RuntimeClass wren-sandbox scheduling.tolerations must tolerate runtime=sandboxed:NoSchedule (key=runtime, operator=Equal, value=sandboxed, effect=NoSchedule)"
  fi
fi

# 4. Deployment phoenix-untrusted edited in place: sets runtimeClassName
#    wren-sandbox, preserves everything else from its manifest, and does NOT
#    hardcode nodeSelector, tolerations, affinity, or nodeName.
T='{.spec.template.spec'
C="$T"'.containers[0]'
d_line=$(k -n "$NS" get deploy phoenix-untrusted -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}'"$T"'.runtimeClassName}{"|"}'"$T"'.nodeName}{"|"}'"$T"'.nodeSelector}{"|"}'"$T"'.tolerations}{"|"}'"$T"'.affinity}' 2>/dev/null)
IFS='|' read -r d_nonce d_replicas d_rc d_nodename d_ns d_tols d_aff <<EOT
$d_line
EOT
if [ "$d_nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-untrusted in $NS is not the one that was deployed (recreated or missing); update it in place"
else
  if [ "$d_replicas" != "1" ]; then
    say_fail "Deployment phoenix-untrusted was scaled to ${d_replicas:-0} replicas; it runs 1"
  fi
  if [ "$d_rc" != "wren-sandbox" ]; then
    say_fail "Deployment phoenix-untrusted spec.template.spec.runtimeClassName must be wren-sandbox (now: ${d_rc:-unset})"
  fi
  if [ -n "$d_nodename" ] || [ -n "$d_ns" ] || [ -n "$d_tols" ] || [ -n "$d_aff" ]; then
    say_fail "Deployment phoenix-untrusted must not set nodeName, nodeSelector, tolerations, or affinity directly (found: nodeName='${d_nodename}', nodeSelector=${d_ns:-none}, tolerations=${d_tols:-none}, affinity=${d_aff:-none}); let RuntimeClass inject scheduling"
  fi
  fields="$T"'.containers[*].image}{"|"}'"$C"'.command}{"|"}'"$C"'.env[*].name}{"|"}'"$C"'.env[*].value}{"|"}'"$C"'.env[0].valueFrom.fieldRef.fieldPath}{"|"}'"$C"'.securityContext.allowPrivilegeEscalation}{"|"}'"$C"'.securityContext.readOnlyRootFilesystem}{"|"}'"$C"'.securityContext.capabilities}{"|"}'"$T"'.securityContext.runAsNonRoot}{"|"}'"$T"'.securityContext.runAsUser}{"|"}'"$T"'.securityContext.runAsGroup}{"|"}'"$T"'.securityContext.seccompProfile.type}'
  reference=$(from_manifest manifests/20-phoenix-untrusted.yaml "$fields")
  if [ -z "$reference" ]; then
    echo "check: could not read phoenix-untrusted from manifests/20-phoenix-untrusted.yaml" >&2
    exit 2
  fi
  if [ "$(k -n "$NS" get deploy phoenix-untrusted -o jsonpath="$fields" 2>/dev/null)" != "$reference" ]; then
    say_fail "Deployment phoenix-untrusted image, command, env, or securityContext was changed; set only runtimeClassName"
  fi
fi

# 5. Live behaviour: phoenix-untrusted rolled out and running Ready on -worker2
#    with runtimeClassName wren-sandbox and admission-injected nodeSelector and
#    toleration.
if [ "$fail" -eq 0 ]; then
  if ! rolled_out phoenix-untrusted "$NS"; then
    say_fail "Deployment phoenix-untrusted is not rolled out and Ready (kubectl -n $NS describe pod -l app=phoenix-untrusted)"
  else
    pod=$(live_pod phoenix-untrusted)
    if [ -z "$pod" ]; then
      say_fail "expected exactly one live phoenix-untrusted pod in $NS"
    else
      p_line=$(k -n "$NS" get pod "$pod" -o jsonpath='{.status.phase}{"|"}{.status.conditions[?(@.type=="Ready")].status}{"|"}{.spec.nodeName}{"|"}{.spec.runtimeClassName}{"|"}{.spec.nodeSelector}' 2>/dev/null)
      IFS='|' read -r p_phase p_ready p_node p_rc p_ns <<EOT
$p_line
EOT
      if [ "$p_phase" != "Running" ] || [ "$p_ready" != "True" ]; then
        say_fail "pod $pod is not Running and Ready (phase=${p_phase:-unset}, Ready=${p_ready:-unset})"
      fi
      if [ "$p_node" != "$SANDBOX_NODE" ]; then
        say_fail "pod $pod is running on ${p_node:-unscheduled}, not sandbox node $SANDBOX_NODE"
      fi
      if [ "$p_rc" != "wren-sandbox" ]; then
        say_fail "pod $pod spec.runtimeClassName is '${p_rc:-unset}', expected wren-sandbox"
      fi
      if [ "$p_ns" != '{"runtime":"sandboxed"}' ]; then
        say_fail "pod $pod does not carry the RuntimeClass-injected nodeSelector {\"runtime\":\"sandboxed\"} (found: ${p_ns:-none})"
      fi
      p_tols=$(k -n "$NS" get pod "$pod" -o jsonpath='{range .spec.tolerations[*]}{.key}|{.operator}|{.value}|{.effect}{"\n"}{end}' 2>/dev/null)
      if ! printf '%s\n' "$p_tols" | grep -E '^runtime\|(Equal)?\|sandboxed\|NoSchedule$' >/dev/null; then
        say_fail "pod $pod does not carry the RuntimeClass-injected toleration runtime=sandboxed:NoSchedule"
      fi
      if [ "$fail" -eq 0 ]; then
        last=""
        ok=0
        for _ in $(seq 1 10); do
          last=$(k -n "$NS" logs "$pod" --tail=1 2>/dev/null)
          case "$last" in
            *"phoenix-untrusted: running on $SANDBOX_NODE") ok=1; break ;;
          esac
          sleep 2
        done
        if [ "$ok" -ne 1 ]; then
          say_fail "pod $pod is not logging execution on $SANDBOX_NODE; latest: ${last:-none}"
        fi
      fi
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: RuntimeClass wren-sandbox schedules phoenix-untrusted onto $SANDBOX_NODE with handler wren-sandbox and admission-injected nodeSelector and toleration"

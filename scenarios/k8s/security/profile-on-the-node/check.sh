#!/usr/bin/env bash
# Grades k8s/security/profile-on-the-node. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - RuntimeDefault (better than Unconfined, and chmod still goes through)
#   - the profile's absolute path, or a name the kubelet does not find (the
#     container is never created)
#   - taking the chmod out of the importer's command, or changing its image
#   - dropping the other security settings on the way
#   - recreating the Deployment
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

T='{.spec.template.spec'
C="$T"'.containers[0]'

line=$(k -n "$NS" get deploy phoenix-importer -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}'"$T"'.securityContext.seccompProfile.type}{"/"}'"$T"'.securityContext.seccompProfile.localhostProfile}{"|"}'"$C"'.securityContext.seccompProfile.type}{"/"}'"$C"'.securityContext.seccompProfile.localhostProfile}' 2>/dev/null)
IFS='|' read -r nonce replicas pod_profile container_profile <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-importer is not the one that was deployed (recreated or missing); edit it in place"
else
  if [ "$replicas" != "1" ]; then
    say_fail "phoenix-importer was scaled to ${replicas:-0} replicas; it runs 1"
  fi
  # 1. What had to stay: the container, and the settings around the profile.
  fields="$T"'.containers[*].image}{"|"}'"$C"'.command}{"|"}'"$C"'.securityContext.allowPrivilegeEscalation}{"|"}'"$C"'.securityContext.readOnlyRootFilesystem}{"|"}'"$C"'.securityContext.capabilities}{"|"}'"$T"'.securityContext.runAsNonRoot}{"|"}'"$T"'.securityContext.runAsUser}{"|"}'"$T"'.securityContext.runAsGroup}'
  reference=$(from_manifest manifests/10-phoenix-importer.yaml "$fields")
  if [ -z "$reference" ]; then
    echo "check: could not read phoenix-importer from the manifest" >&2
    exit 2
  fi
  if [ "$(k -n "$NS" get deploy phoenix-importer -o jsonpath="$fields" 2>/dev/null)" != "$reference" ]; then
    say_fail "phoenix-importer's image, command or another security setting was changed (non-root user, no privilege escalation, read-only root, no capabilities); only the seccomp profile changes"
  fi
  # 2. The profile the container runs under: its own if it has one, else
  #    the pod's.
  effective=$container_profile
  if [ "$effective" = "/" ]; then effective=$pod_profile; fi
  case "$effective" in
    'Localhost/ledger/no-chmod.json') ;;
    'Unconfined/') say_fail "phoenix-importer still runs with seccomp switched off (Unconfined)" ;;
    'RuntimeDefault/') say_fail "phoenix-importer runs under the runtime's default profile, which lets chmod through; the profile written for it is on the node as ledger/no-chmod.json (type Localhost)" ;;
    'Localhost/'*) say_fail "phoenix-importer names the profile '${effective#Localhost/}'; localhostProfile is a path relative to the kubelet's seccomp directory: ledger/no-chmod.json" ;;
    *) say_fail "phoenix-importer's container has no seccomp profile set (pod: ${pod_profile}, container: ${container_profile})" ;;
  esac
fi

# 3. It behaves: the pod that runs now is refused the call.
if [ "$fail" -eq 0 ]; then
  if ! rolled_out phoenix-importer "$NS"; then
    say_fail "phoenix-importer is not running (kubectl -n $NS describe pod -l app=phoenix-importer shows why a container was not created)"
  else
    pod=$(live_pod phoenix-importer)
    last=""
    ok=0
    for _ in $(seq 1 8); do
      if [ -n "$pod" ]; then
        last=$(k -n "$NS" logs "$pod" --tail=1 2>/dev/null)
        case "$last" in
          *'phoenix-importer: chmod refused') ok=1; break ;;
        esac
      fi
      sleep 3
      pod=$(live_pod phoenix-importer)
    done
    if [ "$ok" -ne 1 ]; then
      say_fail "phoenix-importer is not refused the chmod; its latest line: $(printf '%s' "$last" | cut -d' ' -f2-)"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-importer runs under the node's profile ledger/no-chmod.json and is refused the chmod; nothing else about it changed"

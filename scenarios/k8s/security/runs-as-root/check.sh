#!/usr/bin/env bash
# Grades k8s/security/runs-as-root. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes. The facts
# are read from inside the running container (/proc), not from the manifest.
#
# Rejects (reviewers can try them):
#   - a pod-level runAsUser that the container-level runAsUser: 0 overrides
#   - non-root without dropping capabilities (the bounding set stays full)
#   - a writable root filesystem, or a hostPath instead of an emptyDir
#   - a hardened pod whose heartbeat no longer gets written
#   - another image or command; recreating the Deployment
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
# live_pod APP: the name of the one pod with that app label that is not being
# deleted; nothing unless there is exactly one.
live_pod() {
  local pods
  pods=$(k -n "$NS" get pods -l "app=$1" -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep '^|' | cut -d'|' -f2)
  if [ "$(printf '%s\n' "$pods" | grep -c .)" -eq 1 ]; then
    printf '%s' "$pods"
  fi
}
# from_manifest FILE JSONPATH: a field of an object as its manifest has it,
# read with a client-side dry run (nothing is created).
from_manifest() {
  kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null
}

SPEC='{.spec.template.spec'

# 1. Same Deployment, same image and command.
line=$(k -n "$NS" get deploy phoenix-reporter -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}{.spec.template.spec.containers[*].image}{"|"}{.spec.template.spec.securityContext.runAsNonRoot}{"|"}{.spec.template.spec.containers[0].securityContext.runAsNonRoot}{"|"}{.spec.template.spec.volumes[*].hostPath.path}' 2>/dev/null)
IFS='|' read -r nonce replicas image pod_nonroot container_nonroot hostpaths <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-reporter is not the one that was deployed (recreated or missing); edit it in place"
fi
if [ "$replicas" != "1" ] || [ "$image" != "quay.io/curl/curl:8.22.0" ]; then
  say_fail "phoenix-reporter's replicas or containers were changed (replicas ${replicas:-0}, images ${image:-none})"
fi
live=$(k -n "$NS" get deploy phoenix-reporter -o jsonpath="$SPEC"'.containers[0].command[2]}' 2>/dev/null)
reference=$(from_manifest manifests/10-phoenix-reporter.yaml "$SPEC"'.containers[0].command[2]}')
if [ -z "$reference" ]; then
  echo "check: could not read the reference command from the manifest" >&2
  exit 2
fi
if [ "$live" != "$reference" ]; then
  say_fail "phoenix-reporter's command was changed; the pod around it is what gets hardened"
fi
if [ -n "$hostpaths" ]; then
  say_fail "the pod mounts a directory of the node ($hostpaths); scratch space that lives and dies with the pod is an emptyDir"
fi
if [ "$pod_nonroot" != "true" ] && [ "$container_nonroot" != "true" ]; then
  say_fail "nothing refuses root yet: set runAsNonRoot: true, so that the kubelet will not start the container as uid 0 even if the image or a later edit says so"
fi

# 2. The running container, as the kernel sees it.
if ! rolled_out phoenix-reporter "$NS"; then
  say_fail "phoenix-reporter has not finished rolling out (kubectl -n $NS get pods; kubectl -n $NS describe pod -l app=phoenix-reporter)"
else
  probe='id -u; id -g; grep -E "^(CapEff|CapBnd|NoNewPrivs|Seccomp):" /proc/1/status; grep " / " /proc/mounts | head -n 1'
  # The pod that runs now. kubectl exec deploy/NAME may pick the pod the
  # rollout has just replaced, which is still on its way out and is the old,
  # unhardened one.
  pod=$(live_pod phoenix-reporter)
  facts=""
  if [ -n "$pod" ]; then
    facts=$(k -n "$NS" exec "$pod" -c reporter -- sh -c "$probe" 2>/dev/null)
  fi
  uid=$(printf '%s\n' "$facts" | sed -n 1p)
  gid=$(printf '%s\n' "$facts" | sed -n 2p)
  field() { printf '%s\n' "$facts" | awk -v key="$1:" '$1 == key { print $2 }'; }
  rootfs=$(printf '%s\n' "$facts" | awk '$2 == "/" { print $4 }')
  if [ -z "$uid" ]; then
    say_fail "could not look inside the phoenix-reporter container (is it running?)"
  else
    if [ "$uid" != "10001" ] || [ "$gid" != "10001" ]; then
      say_fail "the container runs as uid ${uid} gid ${gid:-unknown}, not 10001:10001 (a runAsUser on the container overrides the pod's)"
    fi
    case "$(field CapEff)" in *[!0]*|'') say_fail "the container has effective capabilities ($(field CapEff))" ;; esac
    case "$(field CapBnd)" in *[!0]*|'') say_fail "capabilities are still in the container's bounding set ($(field CapBnd)); drop ALL" ;; esac
    if [ "$(field NoNewPrivs)" != "1" ]; then
      say_fail "the container can still gain privileges; set allowPrivilegeEscalation: false"
    fi
    if [ "$(field Seccomp)" != "2" ]; then
      say_fail "the container runs without a seccomp filter; set seccompProfile type RuntimeDefault"
    fi
    case "$rootfs" in
      ro|ro,*) ;;
      *) say_fail "the root filesystem is writable; set readOnlyRootFilesystem: true" ;;
    esac
  fi

  # 3. It still does its job.
  last=""
  ok=0
  for _ in $(seq 1 8); do
    if [ -n "$pod" ]; then
      last=$(k -n "$NS" logs "$pod" -c reporter --tail=1 2>/dev/null)
    fi
    case "$last" in *'heartbeat written as uid 10001'*) ok=1; break ;; esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    say_fail "the heartbeat is not being written as uid 10001; the reporter's latest line: ${last:-none}"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-reporter runs as 10001 with no capabilities, no way to gain them, a seccomp filter and a read-only root, and still writes its heartbeat"

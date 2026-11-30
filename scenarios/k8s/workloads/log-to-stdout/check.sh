#!/usr/bin/env bash
# Grades k8s/workloads/log-to-stdout. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - changing the api container to write to stdout instead (its command stays)
#   - a plain init container (it must finish before api starts; tail never does)
#   - a sidecar with the log directory writable, or without the restrictions
#   - a sidecar that prints something other than the file as it grows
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

IMAGE=quay.io/curl/curl:8.22.0
SPEC='{.spec.template.spec'

# 1. Same Deployment, same api container, same volume.
line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}{.spec.template.spec.containers[?(@.name=="api")].image}{"|"}{.spec.template.spec.volumes[?(@.name=="logs")].emptyDir}' 2>/dev/null)
IFS='|' read -r nonce replicas api_image logs_volume <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-api is not the one that was deployed (recreated or missing); add the container to it in place"
fi
if [ "$replicas" != "1" ]; then
  say_fail "phoenix-api was scaled to ${replicas:-0} replicas; it runs 1"
fi
if [ "$api_image" != "$IMAGE" ]; then
  say_fail "the api container is missing or its image was changed (now: ${api_image:-none})"
fi
if [ -z "$logs_volume" ]; then
  say_fail "the volume 'logs' is no longer an emptyDir; it was to stay as it is"
fi
live=$(k -n "$NS" get deploy phoenix-api -o jsonpath="$SPEC"'.containers[?(@.name=="api")].command[2]}' 2>/dev/null)
reference=$(from_manifest manifests/10-phoenix-api.yaml "$SPEC"'.containers[0].command[2]}')
if [ -z "$reference" ]; then
  echo "check: could not read the reference command from the manifest" >&2
  exit 2
fi
if [ "$live" != "$reference" ]; then
  say_fail "the api container's command was changed; it keeps writing to the file, the new container makes the file readable"
fi

# 2. The new container: where it is, what it runs as, what it may touch.
where=""
if [ -n "$(k -n "$NS" get deploy phoenix-api -o jsonpath="$SPEC"'.containers[?(@.name=="log-tail")].name}' 2>/dev/null)" ]; then
  where=containers
elif [ -n "$(k -n "$NS" get deploy phoenix-api -o jsonpath="$SPEC"'.initContainers[?(@.name=="log-tail")].name}' 2>/dev/null)" ]; then
  where=initContainers
  policy=$(k -n "$NS" get deploy phoenix-api -o jsonpath="$SPEC"'.initContainers[?(@.name=="log-tail")].restartPolicy}' 2>/dev/null)
  if [ "$policy" != "Always" ]; then
    say_fail "log-tail is an init container without restartPolicy: Always; it would have to finish before api starts, and tail never finishes"
  fi
fi
if [ -z "$where" ]; then
  say_fail "the pod template has no container named log-tail"
else
  image=$(k -n "$NS" get deploy phoenix-api -o jsonpath="$SPEC.$where"'[?(@.name=="log-tail")].image}' 2>/dev/null)
  mounts=$(k -n "$NS" get deploy phoenix-api -o jsonpath="$SPEC.$where"'[?(@.name=="log-tail")].volumeMounts}' 2>/dev/null)
  context=$(k -n "$NS" get deploy phoenix-api -o jsonpath="$SPEC.$where"'[?(@.name=="log-tail")].securityContext}' 2>/dev/null)
  if [ "$image" != "$IMAGE" ]; then
    say_fail "log-tail runs '${image:-nothing}'; it uses the image the pod already runs ($IMAGE)"
  fi
  case "$mounts" in
    *'"name":"logs","readOnly":true'*) ;;
    *'"name":"logs"'*) say_fail "log-tail mounts the log volume writable; a reader gets it with readOnly: true" ;;
    *) say_fail "log-tail does not mount the volume 'logs'" ;;
  esac
  case "$context" in *'"allowPrivilegeEscalation":false'*) ;; *) say_fail "log-tail may escalate privileges; set allowPrivilegeEscalation: false as on the api container" ;; esac
  case "$context" in *'"readOnlyRootFilesystem":true'*) ;; *) say_fail "log-tail has a writable root filesystem; set readOnlyRootFilesystem: true as on the api container" ;; esac
  case "$context" in *'"drop":["ALL"]'*) ;; *) say_fail "log-tail keeps the default capabilities; drop ALL as on the api container" ;; esac
fi

# 3. It behaves: what log-tail prints keeps up with what api writes.
if [ "$fail" -eq 0 ]; then
  if ! rolled_out phoenix-api "$NS"; then
    say_fail "phoenix-api has not finished rolling out (kubectl -n $NS get pods)"
  else
    seq_of() { sed -n 's/.* seq=\([0-9][0-9]*\) .*/\1/p' | tail -n 1; }
    ok=0
    written=""
    printed=""
    for _ in $(seq 1 10); do
      written=$(k -n "$NS" exec deploy/phoenix-api -c api -- tail -n 1 /var/log/phoenix/access.log 2>/dev/null | seq_of)
      printed=$(k -n "$NS" logs deploy/phoenix-api -c log-tail --tail=1 2>/dev/null | seq_of)
      if [ -n "$written" ] && [ -n "$printed" ] && [ $(( written - printed )) -le 3 ] && [ $(( printed - written )) -le 3 ]; then
        ok=1
        break
      fi
      sleep 3
    done
    if [ "$ok" -ne 1 ]; then
      say_fail "log-tail's output does not follow the file: api has written up to seq=${written:-nothing}, log-tail last printed seq=${printed:-nothing}"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: kubectl logs -c log-tail follows the access log, read-only and restricted, and the api container is unchanged"

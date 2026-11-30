#!/usr/bin/env bash
# Grades k8s/workloads/settings-before-start. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - a ConfigMap or hostPath mounted instead of an init container writing it
#   - a sidecar (restartPolicy Always) or a second regular container
#   - changing the api container's command to write the file itself
#   - the volume writable in the api container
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
# mount_at JSON PATH: the entry of a volumeMounts array (as jsonpath prints
# it) that is mounted at PATH, with or without a trailing slash; empty if
# there is none.
mount_at() {
  printf '%s' "$1" | tr '{' '\n' | grep -E "\"mountPath\":\"$2/?\"" | head -n 1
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

IMAGE=quay.io/curl/curl:8.22.0
SPEC='{.spec.template.spec'

line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}{.spec.template.spec.containers[*].name}{"|"}{.spec.template.spec.containers[*].image}' 2>/dev/null)
IFS='|' read -r nonce replicas names images <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-api is not the one that was deployed (recreated or missing); edit it in place"
fi
if [ "$replicas" != "1" ] || [ "$names" != "api" ] || [ "$images" != "$IMAGE" ]; then
  say_fail "the pod must keep its one regular container, api, with its image (containers: ${names:-none}; images: ${images:-none})"
fi
live=$(k -n "$NS" get deploy phoenix-api -o jsonpath="$SPEC"'.containers[0].command[2]}' 2>/dev/null)
reference=$(from_manifest manifests/10-phoenix-api.yaml "$SPEC"'.containers[0].command[2]}')
if [ -z "$reference" ]; then
  echo "check: could not read the reference command from the manifest" >&2
  exit 2
fi
if [ "$live" != "$reference" ]; then
  say_fail "the api container's command was changed; it reads the file, the init container writes it"
fi

# The init container and the volume the two share.
init=$(k -n "$NS" get deploy phoenix-api -o jsonpath="$SPEC"'.initContainers[?(@.name=="render-settings")].image}{"|"}'"$SPEC"'.initContainers[?(@.name=="render-settings")].restartPolicy}' 2>/dev/null)
case "$init" in
  "$IMAGE|") ;;
  '|'|'') say_fail "the pod template has no init container named render-settings" ;;
  "$IMAGE|Always") say_fail "render-settings has restartPolicy Always, which makes it a sidecar that never completes; an init container runs once and exits" ;;
  *) say_fail "render-settings must use the image the pod already runs (now: ${init%%|*})" ;;
esac
mount=$(mount_at "$(k -n "$NS" get deploy phoenix-api -o jsonpath="$SPEC"'.containers[0].volumeMounts}' 2>/dev/null)" /etc/phoenix)
case "$mount" in
  '') say_fail "the api container has no volume mounted at /etc/phoenix" ;;
  *'"readOnly":true'*) ;;
  *) say_fail "the api container can write to /etc/phoenix; it only reads its settings, so mount the volume readOnly there" ;;
esac
volume=$(printf '%s' "$mount" | sed -n 's/.*"name":"\([^"]*\)".*/\1/p')
if [ -n "$volume" ]; then
  empty_dir=$(k -n "$NS" get deploy phoenix-api -o jsonpath="$SPEC"'.volumes[?(@.name=="'"$volume"'")].emptyDir}' 2>/dev/null)
  if [ -z "$empty_dir" ]; then
    say_fail "volume '$volume' is not an emptyDir; the settings are written when the pod starts, into a volume that belongs to the pod"
  fi
fi

# It behaves: the init container completed and api found the line.
if [ "$fail" -eq 0 ]; then
  if ! rolled_out phoenix-api "$NS"; then
    say_fail "phoenix-api has not finished rolling out (kubectl -n $NS get pods; kubectl -n $NS logs deploy/phoenix-api -c render-settings)"
  else
    last=""
    ok=0
    for _ in 1 2 3 4 5 6 7 8; do
      pod=$(live_pod phoenix-api)
      if [ -n "$pod" ]; then
        last=$(k -n "$NS" logs "$pod" -c api --tail=1 2>/dev/null)
      fi
      case "$last" in *'settings loaded: mode=ledger') ok=1; break ;; esac
      sleep 3
    done
    if [ "$ok" -ne 1 ]; then
      say_fail "the api container did not find the line mode=ledger; it logs: ${last:-nothing}"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: render-settings writes the file before api starts, api reads it from a read-only mount, and its command is unchanged"

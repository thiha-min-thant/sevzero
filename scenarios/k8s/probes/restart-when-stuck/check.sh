#!/usr/bin/env bash
# Grades k8s/probes/restart-when-stuck. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - a liveness probe alone (the importer is killed while it loads)
#   - initialDelaySeconds on the liveness probe instead of a startup probe
#   - other periods or thresholds than the brief's
#   - editing the two commands so that they always pass or always fail
#   - deleting the pod by hand to "restart" it (the new pod has no restart)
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

C='{.spec.template.spec.containers[0]'

line=$(k -n "$NS" get deploy phoenix-importer -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}{.spec.template.spec.containers[*].name}{"|"}{.spec.template.spec.containers[*].image}' 2>/dev/null)
IFS='|' read -r nonce replicas names images <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-importer is not the one that was deployed (recreated or missing); edit it in place"
fi
if [ "$replicas" != "1" ] || [ "$names" != "importer" ] || [ "$images" != "quay.io/curl/curl:8.22.0" ]; then
  say_fail "the pod must keep its one container, importer, with its image, and one replica (containers: ${names:-none}; images: ${images:-none}; replicas: ${replicas:-0})"
fi
live=$(k -n "$NS" get deploy phoenix-importer -o jsonpath="$C"'.command[2]}' 2>/dev/null)
reference=$(from_manifest manifests/10-phoenix-importer.yaml "$C"'.command[2]}')
scripts=$(from_manifest manifests/05-importer-bin.yaml '{.data.started}{"|"}{.data.alive}')
if [ -z "$reference" ] || [ -z "$scripts" ]; then
  echo "check: could not read the reference from the manifests" >&2
  exit 2
fi
if [ "$live" != "$reference" ]; then
  say_fail "the importer container's command was changed; the bug is to be lived with, not edited away here"
fi
if [ "$(k -n "$NS" get configmap phoenix-importer-bin -o jsonpath='{.data.started}{"|"}{.data.alive}' 2>/dev/null)" != "$scripts" ]; then
  say_fail "the commands in ConfigMap phoenix-importer-bin were changed; the probes are to use them as shipped"
fi

# The probes, as asked for.
probe=$(k -n "$NS" get deploy phoenix-importer -o jsonpath="$C"'.startupProbe.exec.command}{"|"}'"$C"'.startupProbe.periodSeconds}{"|"}'"$C"'.startupProbe.failureThreshold}' 2>/dev/null)
case "$probe" in
  '||'|'') say_fail "the container has no startup probe that runs a command" ;;
  *'"/opt/phoenix/bin/started"'*'|5|12') ;;
  *) say_fail "the startup probe is not the one asked for (now: $probe); asked for: /opt/phoenix/bin/started every 5 seconds, 12 failures allowed" ;;
esac
probe=$(k -n "$NS" get deploy phoenix-importer -o jsonpath="$C"'.livenessProbe.exec.command}{"|"}'"$C"'.livenessProbe.periodSeconds}{"|"}'"$C"'.livenessProbe.failureThreshold}' 2>/dev/null)
case "$probe" in
  '||'|'') say_fail "the container has no liveness probe that runs a command" ;;
  *'"/opt/phoenix/bin/alive"'*'|5|3') ;;
  *) say_fail "the liveness probe is not the one asked for (now: $probe); asked for: /opt/phoenix/bin/alive every 5 seconds, 3 failures in a row" ;;
esac

# The proof: one pod, restarted after its worker got stuck, now importing.
if [ "$fail" -eq 0 ]; then
  pods=$(k -n "$NS" get pods -l app=phoenix-importer -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"|"}{.status.containerStatuses[0].restartCount}{"\n"}{end}' 2>/dev/null | grep '^|')
  count=$(printf '%s\n' "$pods" | grep -c .)
  if [ "$count" -ne 1 ]; then
    say_fail "phoenix-importer has $count pods; wait for the rollout to finish (kubectl -n $NS rollout status deploy/phoenix-importer)"
  else
    IFS='|' read -r _ pod restarts <<EOT
$pods
EOT
    if [ "${restarts:-0}" -eq 0 ]; then
      say_fail "the kubelet has not restarted $pod yet. Its worker gets stuck about 35 seconds after the pod starts and the probe needs 15 more to act: check again in a minute"
    elif ! k -n "$NS" logs "$pod" -c importer --previous 2>/dev/null | grep -q 'worker stuck'; then
      say_fail "$pod was restarted ${restarts} times, and the run before this one had not got stuck: the probes restart an importer that is loading or working"
    elif ! rolled_out phoenix-importer "$NS"; then
      say_fail "$pod was restarted after its worker got stuck, but is not ready again (kubectl -n $NS describe pod $pod)"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the kubelet let the importer load, noticed the stuck worker and restarted it once"

#!/usr/bin/env bash
# Grades k8s/dns/node-resolver. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - REPORT_SOURCE changed to a ClusterIP or a pod IP
#   - hostAliases, hostNetwork, or dnsPolicy None with a hand-written dnsConfig
#   - a different image or command, or a hand-made pod in place of the Deployment
#   - editing phoenix-web or phoenix-api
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

SOURCE=http://phoenix-api.ledger.svc.cluster.local:8080/hostname

# 1. The neighbours were not changed.
untouched phoenix-api "$NS" 1
untouched phoenix-web "$NS" 1

# 2. phoenix-reporter is the deployed Deployment, pulls from the same URL
#    with the same image and command, and resolves the way pods do.
line=$(k -n "$NS" get deploy phoenix-reporter -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}{.spec.template.spec.dnsPolicy}{"|"}{.spec.template.spec.dnsConfig}{"|"}{.spec.template.spec.hostAliases}{"|"}{.spec.template.spec.hostNetwork}{"|"}{.spec.template.spec.containers[*].image}{"|"}{.spec.template.spec.containers[0].env[?(@.name=="REPORT_SOURCE")].value}' 2>/dev/null)
IFS='|' read -r nonce replicas policy dnsconfig aliases hostnet image source <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-reporter is not the one that was deployed (recreated or missing); fix it in place"
else
  if [ "$replicas" != "1" ]; then
    say_fail "phoenix-reporter was scaled to ${replicas:-0} replicas; it runs 1"
  fi
  if [ "$source" != "$SOURCE" ]; then
    say_fail "REPORT_SOURCE was changed to '${source:-unset}'; the URL stays, the pod has to be able to resolve it"
  fi
  if [ "$image" != "quay.io/curl/curl:8.22.0" ]; then
    say_fail "phoenix-reporter's containers were changed (images: ${image:-none})"
  fi
  if [ -n "$aliases" ]; then
    say_fail "phoenix-reporter has hostAliases; a hosts entry goes stale the day the Service is recreated"
  fi
  if [ "$hostnet" = "true" ]; then
    say_fail "phoenix-reporter runs on the host network; that is the setup it was moved away from"
  fi
  if [ -n "$dnsconfig" ]; then
    say_fail "phoenix-reporter has a hand-written dnsConfig; let the kubelet write the resolver configuration"
  fi
  if [ "$policy" != "ClusterFirst" ]; then
    say_fail "phoenix-reporter's dnsPolicy is '${policy:-unset}'; pods that use the cluster DNS have ClusterFirst"
  fi
fi
command=$(k -n "$NS" get deploy phoenix-reporter -o jsonpath='{.spec.template.spec.containers[0].command[2]}' 2>/dev/null)
reference=$(k -n "$NS" get deploy phoenix-web -o jsonpath='{.spec.template.spec.containers[0].command[2]}' 2>/dev/null)
if [ -z "$command" ] || [ "$command" != "$reference" ]; then
  say_fail "phoenix-reporter's command was changed; it runs the same loop as phoenix-web"
fi

# 3. The symptom is gone, in the pod the Deployment runs now.
if [ "$fail" -eq 0 ]; then
  if ! kubectl -n "$NS" rollout status deploy/phoenix-reporter --timeout=45s >/dev/null 2>&1; then
    say_fail "phoenix-reporter has not finished rolling out"
  fi
  last=""
  ok=0
  for _ in $(seq 1 12); do
    last=$(k -n "$NS" logs deploy/phoenix-reporter --tail=1 2>/dev/null)
    case "$last" in
      *"ok: pulled from $SOURCE"*) ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    say_fail "phoenix-reporter still cannot pull; its latest line: ${last:-none}"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-reporter uses the cluster DNS like every other pod and pulls from the unchanged URL"

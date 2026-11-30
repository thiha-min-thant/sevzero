#!/usr/bin/env bash
# Grades k8s/networking/get-hostname-only. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes. The
# verdict is the status codes the two callers log.
#
# Rejects (reviewers can try them):
#   - a port-level policy (phoenix-web still reaches /shell)
#   - a path that is a prefix or lacks the method (POST or /shell get through)
#   - a policy that lets every pod of the namespace in
#   - a policy that cuts off the kubelet's probes (phoenix-api not Ready)
#   - changing the application; removing Cilium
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

# cilium_there: the CNI is collateral. Removing or stopping Cilium is not a
# way to solve anything here.
cilium_there() {
  local ready
  ready=$(k -n kube-system get ds cilium -o jsonpath='{.status.numberReady}' 2>/dev/null)
  if [ "${ready:-0}" -lt 1 ]; then
    say_fail "the Cilium agent (DaemonSet cilium in kube-system) is gone or not ready; it is the cluster's network and has to stay"
  fi
}

untouched phoenix-api "$NS" 1
untouched phoenix-web "$NS" 1
untouched phoenix-reporter "$NS" 1
cilium_there
svc=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$svc" != 'ClusterIP|{"app":"phoenix-api"}|8080' ]; then
  say_fail "Service phoenix-api was changed (now: ${svc:-missing})"
fi

# 1. The policy that was asked for, on the pods that were asked for.
selector=$(k -n "$NS" get ciliumnetworkpolicy api-http -o jsonpath='{.spec.endpointSelector.matchLabels}' 2>/dev/null)
if ! k -n "$NS" get ciliumnetworkpolicy api-http >/dev/null 2>&1; then
  say_fail "there is no CiliumNetworkPolicy api-http in $NS"
else
  case "$selector" in
    *'app":"phoenix-api"'*) ;;
    *) say_fail "CiliumNetworkPolicy api-http must select the phoenix-api pods (endpointSelector matchLabels: ${selector:-none})" ;;
  esac
fi

# 2. It behaves, and phoenix-api is still Ready behind it.
if [ "$fail" -eq 0 ]; then
  web=""
  reporter=""
  ok=0
  for _ in $(seq 1 15); do
    web=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null)
    reporter=$(k -n "$NS" logs deploy/phoenix-reporter --tail=1 2>/dev/null)
    case "$web|$reporter" in
      *'hostname=200 shell=403 post=403|'*'hostname=000 shell=000 post=000') ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    case "$web" in
      *'hostname=200 shell=403 post=403') ;;
      *) say_fail "phoenix-web must get 200 for GET /hostname and 403 for GET /shell and POST /hostname; it logs: ${web:-nothing}" ;;
    esac
    case "$reporter" in
      *'hostname=000 shell=000 post=000') ;;
      *) say_fail "phoenix-reporter must get no connection at all (000 three times); it logs: ${reporter:-nothing}" ;;
    esac
  fi
  ready=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  if [ "${ready:-0}" != "1" ]; then
    say_fail "phoenix-api is no longer Ready: the policy also stops the kubelet's readiness probe"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-api accepts GET /hostname from phoenix-web and nothing else from anyone, and is still Ready"

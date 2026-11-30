#!/usr/bin/env bash
# Grades k8s/networking/node-port-for-the-partner. Exit 0 pass, 1 fail. One
# FAIL line per problem; never changes the cluster; stays well inside 2
# minutes.
#
# Rejects (reviewers can try them):
#   - turning the existing Service into a NodePort one
#   - a NodePort Service on another node port, or with a selector of its own
#     (kubectl create service nodeport selects app=<the Service's name>)
#   - a hostPort or hostNetwork on phoenix-api instead of a Service
#   - changing phoenix-api or the probe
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

untouched phoenix-api "$NS" 2
untouched wren-probe "$NS" 1
line=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}{"|"}{.spec.ports[*].targetPort}' 2>/dev/null)
if [ "$line" != "$SEV_NONCE"'|ClusterIP|{"app":"phoenix-api"}|8080|8080' ]; then
  say_fail "Service phoenix-api was changed or recreated; callers inside the cluster keep it as it was, and the partner gets a Service of its own"
fi

# 1. The Service that was asked for.
line=$(k -n "$NS" get svc phoenix-api-partner -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{range .spec.ports[*]}{.protocol}/{.port}/{.targetPort}/{.nodePort},{end}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no Service phoenix-api-partner in $NS"
else
  IFS='|' read -r type selector ports <<EOT
$line
EOT
  if [ "$type" != "NodePort" ]; then
    say_fail "Service phoenix-api-partner is of type ${type:-unset}; the brief asks for NodePort, the type that opens a port on every node"
  fi
  if [ "$selector" != '{"app":"phoenix-api"}' ]; then
    say_fail "Service phoenix-api-partner selects ${selector:-nothing}; it has to select the phoenix-api pods and nothing else (app=phoenix-api, as the Service phoenix-api does)"
  fi
  case "$ports" in
    'TCP/8080/8080/30080,'|'TCP/8080/http/30080,') ;;
    *) say_fail "Service phoenix-api-partner must have one port: TCP, port 8080, to the pods' port 8080, as node port 30080 (now, as protocol/port/targetPort/nodePort: ${ports:-none})" ;;
  esac
fi

# 2. It behaves: the partner's calls to a node are answered by phoenix-api.
if [ "$fail" -eq 0 ]; then
  ok=0
  last=""
  for _ in $(seq 1 10); do
    last=$(k -n "$NS" logs deploy/wren-probe --tail=3 2>/dev/null)
    if [ "$(printf '%s\n' "$last" | grep -c 'ok: node port 30080 answered by phoenix-api-')" -eq 3 ]; then
      ok=1
      break
    fi
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    say_fail "wren-probe's last three calls to node port 30080 were not all answered by a phoenix-api pod; its latest line: $(printf '%s\n' "$last" | tail -n 1 | cut -d' ' -f2-)"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: node port 30080 reaches phoenix-api through Service phoenix-api-partner, and the Service inside the cluster is as it was"

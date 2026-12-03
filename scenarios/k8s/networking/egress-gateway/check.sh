#!/usr/bin/env bash
# Grades k8s/networking/egress-gateway. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes. The
# verdict is the source IP observed by the external endpoints for all three
# callers, combined with exact policy scope and untouched collateral.
#
# Rejects (reviewers can try them):
#   - destinationCIDRs wider than 198.51.100.50/32 (0.0.0.0/0, 198.51.100.0/24)
#   - missing namespace scope (gameday/phoenix-reporter also exits via worker2)
#   - overly wide pod selector (ledger/phoenix-web also exits via worker2)
#   - moving phoenix-reporter onto worker2 instead of using an egress gateway
#   - moving the role=egress-gateway label to another node
#   - editing the Deployments or removing/reconfiguring Cilium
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
# sha256_of TEXT: the hex digest, with whichever tool the host has.
sha256_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | sha256sum)
  else
    digest=$(printf '%s' "$1" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}
# untouched DEPLOY NAMESPACE REPLICAS: the Deployment is the one setup
# deployed (nonce), has not been edited since (generation 2), still asks for
# the replicas it was deployed with and has them available.
untouched() {
  local name=$1 ns=$2 want=$3 line nonce generation replicas avail
  line=$(k -n "$ns" get deploy "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}{"|"}{.status.availableReplicas}' 2>/dev/null)
  IFS='|' read -r nonce generation replicas avail <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "Deployment $name in $ns is not the one that was deployed (recreated or missing); it was not to be touched"
  elif [ "$generation" != "2" ]; then
    say_fail "Deployment $name in $ns was edited after it was deployed (generation ${generation:-unset}); it was not to be changed"
  elif [ "$replicas" != "$want" ]; then
    say_fail "Deployment $name in $ns was scaled to ${replicas:-0} replicas; it runs $want"
  elif [ "${avail:-0}" != "$want" ]; then
    say_fail "Deployment $name in $ns has ${avail:-0} available replicas (expected $want)"
  fi
}
# on_node NS APP EXPECTED_NODE: every non-terminating pod with app=APP is on
# EXPECTED_NODE.
on_node() {
  local ns=$1 app=$2 want_node=$3 lines line found=0 bad=""
  lines=$(k -n "$ns" get pods -l "app=$app" -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.spec.nodeName}{"\n"}{end}' 2>/dev/null || true)
  while IFS='|' read -r del node; do
    [ -n "$del" ] && continue
    [ -n "$node" ] || continue
    found=$(( found + 1 ))
    if [ "$node" != "$want_node" ]; then
      bad="$bad $node"
    fi
  done <<EOT
$lines
EOT
  if [ "$found" -ne 1 ] || [ -n "$bad" ]; then
    say_fail "pod app=$app in $ns must stay running on $want_node (found $found live pod(s), off-node:${bad:- none})"
  fi
}
# last_two_end NS DEPLOY SUFFIX: true when the last two log lines both end
# with " SUFFIX" (literal string match, no regex dot hazard).
last_two_end() {
  local ns=$1 deploy=$2 suffix=$3 lines line n=0
  lines=$(k -n "$ns" logs "deploy/$deploy" --tail=2 2>/dev/null || true)
  while IFS= read -r line; do
    case "$line" in
      *" $suffix") n=$(( n + 1 )) ;;
    esac
  done <<EOT
$lines
EOT
  [ "$n" -eq 2 ]
}

# 1. Identify the workload node and egress gateway node from setup's hashes
#    so moving node labels cannot move the target.
marks=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/workload-node}{"|"}{.metadata.annotations.ledger\.internal/gateway-node}' 2>/dev/null)
IFS='|' read -r ns_nonce w1_hash w2_hash <<EOT
$marks
EOT
WORKER1=""
WORKER2=""
while IFS= read -r node; do
  [ -n "$node" ] || continue
  h=$(sha256_of "$SEV_NONCE:$node")
  if [ "$h" = "$w1_hash" ]; then WORKER1=$node; fi
  if [ "$h" = "$w2_hash" ]; then WORKER2=$node; fi
done <<EOT
$(k get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
EOT
if [ "$ns_nonce" != "$SEV_NONCE" ] || [ -z "$WORKER1" ] || [ -z "$WORKER2" ]; then
  echo "FAIL: namespace $NS or the worker nodes are not the ones that were deployed (recreated or missing); start the scenario again"
  exit 1
fi

W1_IP=$(k get node "$WORKER1" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null)
W2_IP=$(k get node "$WORKER2" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null)
if [ -z "$W1_IP" ] || [ -z "$W2_IP" ]; then
  echo "FAIL: could not read InternalIP for $WORKER1 or $WORKER2"
  exit 1
fi

# 2. Collateral: node labels, Deployments, pod placement, and Cilium.
gw_nodes=$(k get nodes -l role=egress-gateway -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)
wl_nodes=$(k get nodes -l role=workload -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)
if [ "$gw_nodes" != "$WORKER2" ]; then
  say_fail "node label role=egress-gateway must stay on $WORKER2 and no other node (currently on: ${gw_nodes:-none})"
fi
if [ "$wl_nodes" != "$WORKER1" ]; then
  say_fail "node label role=workload must stay on $WORKER1 and no other node (currently on: ${wl_nodes:-none})"
fi

untouched phoenix-reporter "$NS" 1
untouched phoenix-web "$NS" 1
untouched phoenix-reporter gameday 1
untouched wren-sink gameday 1
on_node "$NS" phoenix-reporter "$WORKER1"
on_node "$NS" phoenix-web "$WORKER1"
on_node gameday phoenix-reporter "$WORKER1"

node_count=$(k get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -c . || true)
cilium_ready=$(k -n kube-system get ds cilium -o jsonpath='{.status.numberReady}' 2>/dev/null)
op_avail=$(k -n kube-system get deploy cilium-operator -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
if [ "${cilium_ready:-0}" -lt "${node_count:-3}" ] || [ "${op_avail:-0}" -lt 1 ]; then
  say_fail "Cilium (ds/cilium ready=${cilium_ready:-0}/${node_count:-3}, deploy/cilium-operator available=${op_avail:-0}) is degraded or missing; it must stay running"
fi
cfg=$(k -n kube-system get cm cilium-config -o jsonpath='{.data.enable-egress-gateway}{"|"}{.data.enable-bpf-masquerade}{"|"}{.data.kube-proxy-replacement}' 2>/dev/null)
if [ "$cfg" != "true|true|true" ]; then
  say_fail "cilium-config was changed (enable-egress-gateway|enable-bpf-masquerade|kube-proxy-replacement = ${cfg:-unset}); do not alter Cilium's configuration"
fi

# 3. The CiliumEgressGatewayPolicy itself: exact name, sole policy, exact CIDR.
policies=$(k get ciliumegressgatewaypolicies -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -v '^$' || true)
policy_count=$(printf '%s\n' "$policies" | grep -c . || true)
if ! k get ciliumegressgatewaypolicies reporter-egress >/dev/null 2>&1; then
  say_fail "there is no CiliumEgressGatewayPolicy named reporter-egress"
else
  if [ "$policy_count" -ne 1 ]; then
    say_fail "expected only CiliumEgressGatewayPolicy reporter-egress, found: $(printf '%s' "$policies" | tr '\n' ' ')"
  fi
  cidrs=$(k get ciliumegressgatewaypolicies reporter-egress -o jsonpath='{range .spec.destinationCIDRs[*]}{@}{","}{end}' 2>/dev/null)
  if [ "$cidrs" != "198.51.100.50/32," ]; then
    say_fail "CiliumEgressGatewayPolicy reporter-egress must target destinationCIDRs [\"198.51.100.50/32\"] only (found: ${cidrs:-none})"
  fi
  gw_sel=$(k get ciliumegressgatewaypolicies reporter-egress -o jsonpath='{.spec.egressGateway.nodeSelector}' 2>/dev/null)
  if [ -z "$gw_sel" ] || [ "$gw_sel" = "{}" ]; then
    say_fail "CiliumEgressGatewayPolicy reporter-egress must select the egress gateway node under spec.egressGateway.nodeSelector"
  fi
fi

# 4. Behavioural verdict: ledger/phoenix-reporter reaches 198.51.100.50 via
#    WORKER2's IP and 198.51.100.60 via WORKER1's IP, while ledger/phoenix-web
#    and gameday/phoenix-reporter both keep exiting via WORKER1's IP.
if [ "$fail" -eq 0 ]; then
  ok=0
  for _ in $(seq 1 15); do
    if last_two_end "$NS" phoenix-reporter "partner=$W2_IP other=$W1_IP" \
      && last_two_end "$NS" phoenix-web "partner=$W1_IP" \
      && last_two_end gameday phoenix-reporter "partner=$W1_IP"; then
      ok=1
      break
    fi
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    rep_last=$(k -n "$NS" logs deploy/phoenix-reporter --tail=1 2>/dev/null || true)
    web_last=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)
    gd_last=$(k -n gameday logs deploy/phoenix-reporter --tail=1 2>/dev/null || true)
    if ! last_two_end "$NS" phoenix-reporter "partner=$W2_IP other=$W1_IP"; then
      case "$rep_last" in
        *" partner=$W2_IP other=$W2_IP")
          say_fail "phoenix-reporter in $NS is sending 198.51.100.60 through the egress gateway too; only 198.51.100.50/32 should use $WORKER2 ($W2_IP); latest line: ${rep_last:-nothing}" ;;
        *)
          say_fail "phoenix-reporter in $NS must reach 198.51.100.50 from $WORKER2 ($W2_IP) and 198.51.100.60 from $WORKER1 ($W1_IP); latest line: ${rep_last:-nothing}" ;;
      esac
    fi
    if ! last_two_end "$NS" phoenix-web "partner=$W1_IP"; then
      say_fail "phoenix-web in $NS must keep exiting from $WORKER1 ($W1_IP), not through the egress gateway; latest line: ${web_last:-nothing}"
    fi
    if ! last_two_end gameday phoenix-reporter "partner=$W1_IP"; then
      say_fail "phoenix-reporter in gameday must keep exiting from $WORKER1 ($W1_IP); scope reporter-egress to namespace $NS; latest line: ${gd_last:-nothing}"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: ledger/phoenix-reporter exits to 198.51.100.50 via $WORKER2 ($W2_IP), 198.51.100.60 and the other callers stay on $WORKER1 ($W1_IP), and collateral is untouched"

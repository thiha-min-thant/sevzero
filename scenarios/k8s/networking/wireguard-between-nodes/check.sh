#!/usr/bin/env bash
# Grades k8s/networking/wireguard-between-nodes. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - patching cilium-config without rolling ds/cilium
#   - setting enable-wireguard without encrypt-node (no node-to-node encryption)
#   - enabling IPsec or zTunnel instead of WireGuard
#   - moving phoenix-web onto phoenix-api's node to avoid cross-node traffic
#   - editing or scaling Deployments or Service phoenix-api
#   - changing Cilium's enable-hubble, ipam, or routing-mode settings, or
#     degrading ds/cilium / deploy/cilium-operator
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
sha256_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | sha256sum)
  else
    digest=$(printf '%s' "$1" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}
# untouched DEPLOY NAMESPACE REPLICAS: nonce, generation 2, expected replicas
# and availableReplicas.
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
# on_node NS APP EXPECTED_NODE: exactly one live pod with app=APP on EXPECTED_NODE.
on_node() {
  local ns=$1 app=$2 want_node=$3 lines del node found=0 bad=""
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
# cilium_pod_on NODE: name of the non-terminating cilium agent pod on NODE.
cilium_pod_on() {
  local want_node=$1 lines del node name
  lines=$(k -n kube-system get pods -l k8s-app=cilium -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.spec.nodeName}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
  while IFS='|' read -r del node name; do
    [ -n "$del" ] && continue
    if [ "$node" = "$want_node" ]; then
      printf '%s' "$name"
      return 0
    fi
  done <<EOT
$lines
EOT
}
# last_two_ok NS DEPLOY: true when the last two log lines both show api=ok(phoenix-api-...).
last_two_ok() {
  local ns=$1 deploy=$2 lines line n=0
  lines=$(k -n "$ns" logs "deploy/$deploy" --tail=2 2>/dev/null || true)
  while IFS= read -r line; do
    case "$line" in
      *" api=ok(phoenix-api-"*")") n=$(( n + 1 )) ;;
    esac
  done <<EOT
$lines
EOT
  [ "$n" -eq 2 ]
}
is_uint() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# 1. Identify control-plane, web worker, and api worker from setup's hashes.
marks=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/cp-node}{"|"}{.metadata.annotations.ledger\.internal/web-node}{"|"}{.metadata.annotations.ledger\.internal/api-node}' 2>/dev/null)
IFS='|' read -r ns_nonce cp_hash web_hash api_hash <<EOT
$marks
EOT
CP_NODE=""
WEB_NODE=""
API_NODE=""
node_count=0
while IFS= read -r node; do
  [ -n "$node" ] || continue
  node_count=$(( node_count + 1 ))
  h=$(sha256_of "$SEV_NONCE:$node")
  if [ "$h" = "$cp_hash" ]; then CP_NODE=$node; fi
  if [ "$h" = "$web_hash" ]; then WEB_NODE=$node; fi
  if [ "$h" = "$api_hash" ]; then API_NODE=$node; fi
done <<EOT
$(k get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
EOT
if [ "$ns_nonce" != "$SEV_NONCE" ] || [ -z "$CP_NODE" ] || [ -z "$WEB_NODE" ] || [ -z "$API_NODE" ]; then
  echo "FAIL: namespace $NS or the cluster nodes are not the ones that were deployed (recreated or missing); start the scenario again"
  exit 1
fi
expected_peers=$(( node_count - 1 ))
if [ "$expected_peers" -lt 2 ]; then expected_peers=2; fi

# 2. Collateral: workloads, pod placement, Service, and Cilium DaemonSet/Operator.
untouched phoenix-api "$NS" 1
untouched phoenix-web "$NS" 1
on_node "$NS" phoenix-web "$WEB_NODE"
on_node "$NS" phoenix-api "$API_NODE"

svc=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}/{.spec.ports[*].targetPort}' 2>/dev/null)
if [ "$svc" != "$SEV_NONCE"'|ClusterIP|{"app":"phoenix-api"}|8080/8080' ]; then
  say_fail "Service phoenix-api in $NS was changed or recreated (now: ${svc:-missing}); it was not to be touched"
fi

ds_line=$(k -n kube-system get ds cilium -o jsonpath='{.status.numberReady}{"|"}{.status.updatedNumberScheduled}{"|"}{.status.desiredNumberScheduled}' 2>/dev/null)
IFS='|' read -r cilium_ready cilium_updated cilium_desired <<EOT
$ds_line
EOT
op_avail=$(k -n kube-system get deploy cilium-operator -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
cilium_healthy=1
if [ "${cilium_ready:-0}" -lt "$node_count" ] \
   || [ "${cilium_ready:-0}" != "${cilium_desired:-0}" ] \
   || [ "${cilium_updated:-0}" != "${cilium_desired:-0}" ]; then
  say_fail "DaemonSet cilium in kube-system is not fully rolled out and ready (ready=${cilium_ready:-0}, updated=${cilium_updated:-0}, desired=${cilium_desired:-0}); wait for rollout status ds/cilium"
  cilium_healthy=0
fi
if [ "${op_avail:-0}" -lt 1 ]; then
  say_fail "Deployment cilium-operator in kube-system has ${op_avail:-0} available replicas; it must stay running"
fi

# 3. ConfigMap kube-system/cilium-config: WireGuard + node encryption enabled,
#    no IPsec/zTunnel, existing CNI/Hubble settings intact.
cfg=$(k -n kube-system get cm cilium-config -o jsonpath='{.data.enable-wireguard}{"|"}{.data.encrypt-node}{"|"}{.data.enable-ipsec}{"|"}{.data.enable-ztunnel}{"|"}{.data.enable-hubble}{"|"}{.data.ipam}{"|"}{.data.routing-mode}' 2>/dev/null)
IFS='|' read -r cm_wg cm_node cm_ipsec cm_ztunnel cm_hubble cm_ipam cm_routing <<EOT
$cfg
EOT
if [ "$cm_ipsec" = "true" ]; then
  say_fail "ConfigMap cilium-config enables IPsec (enable-ipsec=true); configure WireGuard instead"
fi
if [ "$cm_ztunnel" = "true" ]; then
  say_fail "ConfigMap cilium-config enables zTunnel (enable-ztunnel=true); configure WireGuard instead"
fi
if [ "$cm_wg" != "true" ]; then
  say_fail "ConfigMap cilium-config in kube-system must set enable-wireguard to \"true\" (now: ${cm_wg:-unset})"
fi
if [ "$cm_node" != "true" ]; then
  say_fail "ConfigMap cilium-config in kube-system must set encrypt-node to \"true\" for node-to-node encryption (now: ${cm_node:-unset})"
fi
if [ "$cm_hubble" != "true" ] || [ "$cm_ipam" != "kubernetes" ] || [ "$cm_routing" != "tunnel" ]; then
  say_fail "ConfigMap cilium-config altered existing CNI settings (enable-hubble=${cm_hubble:-unset}, ipam=${cm_ipam:-unset}, routing-mode=${cm_routing:-unset}); keep them unchanged"
fi

# 4. Live agent state on every node: WireGuard active on cilium_wg0 with all
#    peers connected, and NodeEncryption active on both worker nodes.
web_cilium=""
api_cilium=""
if [ "$cilium_healthy" -eq 1 ]; then
  for role_node in "cp|$CP_NODE" "worker|$WEB_NODE" "worker|$API_NODE"; do
    role=${role_node%%|*}
    node=${role_node#*|}
    pod=$(cilium_pod_on "$node")
    if [ -z "$pod" ]; then
      say_fail "could not find a running Cilium agent pod on node $node"
      continue
    fi
    if [ "$node" = "$WEB_NODE" ]; then web_cilium=$pod; fi
    if [ "$node" = "$API_NODE" ]; then api_cilium=$pod; fi

    enc_out=$(k -n kube-system exec "$pod" -c cilium-agent -- cilium-dbg encrypt status 2>/dev/null || true)
    mode=$(printf '%s\n' "$enc_out" | awk -F':' '/^Encryption:/ { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit }')
    iface=$(printf '%s\n' "$enc_out" | awk -F':' '/^Interface:/ { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit }')
    pubkey=$(printf '%s\n' "$enc_out" | awk -F':' '/Public key:/ { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit }')
    peers=$(printf '%s\n' "$enc_out" | awk -F':' '/Number of peers:/ { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit }')

    if [ "$mode" != "Wireguard" ]; then
      if [ "$mode" = "Disabled" ]; then
        say_fail "Cilium agent $pod on $node still reports Encryption: Disabled; roll DaemonSet cilium after updating cilium-config"
      else
        say_fail "Cilium agent $pod on $node reports Encryption: ${mode:-unknown}; expected Wireguard"
      fi
      continue
    fi
    if [ "$iface" != "cilium_wg0" ] || [ -z "$pubkey" ]; then
      say_fail "Cilium agent $pod on $node does not have WireGuard interface cilium_wg0 with a public key (interface=${iface:-none})"
    fi
    if ! is_uint "$peers" || [ "$peers" -lt "$expected_peers" ]; then
      say_fail "Cilium agent $pod on $node has ${peers:-0} WireGuard peer(s); expected at least $expected_peers"
    fi

    st_line=$(k -n kube-system exec "$pod" -c cilium-agent -- cilium-dbg status 2>/dev/null | grep '^Encryption:' || true)
    if [ "$role" = "worker" ]; then
      case "$st_line" in
        *Wireguard*'NodeEncryption: Enabled'*) ;;
        *) say_fail "Cilium agent $pod on worker $node does not have node-to-node encryption active (status: ${st_line:-missing}); set encrypt-node: \"true\" and roll DaemonSet cilium" ;;
      esac
    else
      case "$st_line" in
        *Wireguard*'NodeEncryption: Enabled'*|*Wireguard*'NodeEncryption: OptedOut'*) ;;
        *) say_fail "Cilium agent $pod on control-plane $node still has node-to-node encryption disabled (status: ${st_line:-missing}); roll DaemonSet cilium after setting encrypt-node: \"true\"" ;;
      esac
    fi
  done
fi

# 5. Live behavioural verdict: cross-node HTTP keeps succeeding and packets
#    actively traverse cilium_wg0 between WEB_NODE and API_NODE.
if [ "$fail" -eq 0 ]; then
  web_ok=0
  for _ in $(seq 1 12); do
    if last_two_ok "$NS" phoenix-web; then
      web_ok=1
      break
    fi
    sleep 3
  done
  if [ "$web_ok" -ne 1 ]; then
    last=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)
    say_fail "phoenix-web on $WEB_NODE is not receiving healthy cross-node answers from phoenix-api on $API_NODE (latest log: ${last:-none})"
  fi

  # shellcheck disable=SC2016
  tx1=$(k -n kube-system exec "$web_cilium" -c cilium-agent -- sh -c 'cat "$1"' pass1 /sys/class/net/cilium_wg0/statistics/tx_packets 2>/dev/null || true)
  # shellcheck disable=SC2016
  rx1=$(k -n kube-system exec "$api_cilium" -c cilium-agent -- sh -c 'cat "$1"' pass1 /sys/class/net/cilium_wg0/statistics/rx_packets 2>/dev/null || true)
  sleep 5
  # shellcheck disable=SC2016
  tx2=$(k -n kube-system exec "$web_cilium" -c cilium-agent -- sh -c 'cat "$1"' pass2 /sys/class/net/cilium_wg0/statistics/tx_packets 2>/dev/null || true)
  # shellcheck disable=SC2016
  rx2=$(k -n kube-system exec "$api_cilium" -c cilium-agent -- sh -c 'cat "$1"' pass2 /sys/class/net/cilium_wg0/statistics/rx_packets 2>/dev/null || true)

  if ! is_uint "$tx1" || ! is_uint "$tx2" || ! is_uint "$rx1" || ! is_uint "$rx2"; then
    say_fail "could not read cilium_wg0 packet counters on $WEB_NODE/$API_NODE (tx=${tx1:-?}/${tx2:-?}, rx=${rx1:-?}/${rx2:-?})"
  elif [ "$tx2" -le "$tx1" ] || [ "$rx2" -le "$rx1" ]; then
    say_fail "cilium_wg0 packet counters did not advance across nodes ($WEB_NODE tx $tx1->$tx2, $API_NODE rx $rx1->$rx2); cross-node pod traffic is not traversing WireGuard"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: Cilium WireGuard and node-to-node encryption are active on cilium_wg0 across all $node_count nodes ($expected_peers peers each), cross-node traffic from phoenix-web ($WEB_NODE) to phoenix-api ($API_NODE) traverses cilium_wg0, and collateral is untouched"

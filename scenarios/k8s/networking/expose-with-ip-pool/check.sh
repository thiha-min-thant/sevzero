#!/usr/bin/env bash
# Grades k8s/networking/expose-with-ip-pool. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - CiliumLoadBalancerIPPool with no serviceSelector (phoenix-internal gets an IP)
#   - CiliumLoadBalancerIPPool with CIDR outside 198.51.100.240/28 or disabled
#   - missing CiliumL2AnnouncementPolicy, or externalIPs: true without loadBalancerIPs: true
#   - CiliumL2AnnouncementPolicy without nodeSelector role=edge (lets control-plane announce)
#   - CiliumL2AnnouncementPolicy without serviceSelector or without interfaces
#   - Service phoenix-edge with manual spec.externalIPs, wrong type, wrong port or wrong selector
#   - editing phoenix-api, phoenix-internal, wren-probe, node labels, or Cilium config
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
# in_pool_range IP: true when IP is a dotted IPv4 address in 198.51.100.240/28.
in_pool_range() {
  local ip=$1 a="" b="" c="" d="" extra=""
  IFS='.' read -r a b c d extra <<EOT
$ip
EOT
  [ -z "$extra" ] && [ "$a" = "198" ] && [ "$b" = "51" ] && [ "$c" = "100" ] || return 1
  case "$d" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$d" -ge 240 ] && [ "$d" -le 255 ]
}
# block_in_pool CIDR START STOP: true when one spec.blocks entry stays strictly
# inside 198.51.100.240/28.
block_in_pool() {
  local cidr=$1 start=$2 stop=$3 net prefix
  if [ -n "$cidr" ]; then
    case "$cidr" in
      */*)
        net=${cidr%/*}
        prefix=${cidr#*/}
        ;;
      *) return 1 ;;
    esac
    case "$prefix" in
      ''|*[!0-9]*) return 1 ;;
    esac
    [ "$prefix" -ge 28 ] && [ "$prefix" -le 32 ] && in_pool_range "$net"
  elif [ -n "$start" ] && [ -n "$stop" ]; then
    in_pool_range "$start" && in_pool_range "$stop"
  else
    return 1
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

# 1. Identify control-plane and edge nodes from setup's hashes so relabelling
#    the control plane cannot move the allowed announcers.
marks=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/cp-node}{"|"}{.metadata.annotations.ledger\.internal/edge-1}{"|"}{.metadata.annotations.ledger\.internal/edge-2}' 2>/dev/null)
IFS='|' read -r ns_nonce cp_hash e1_hash e2_hash <<EOT
$marks
EOT
CP_NODE=""
EDGE1=""
EDGE2=""
while IFS= read -r node; do
  [ -n "$node" ] || continue
  h=$(sha256_of "$SEV_NONCE:$node")
  if [ "$h" = "$cp_hash" ]; then CP_NODE=$node; fi
  if [ "$h" = "$e1_hash" ]; then EDGE1=$node; fi
  if [ "$h" = "$e2_hash" ]; then EDGE2=$node; fi
done <<EOT
$(k get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
EOT
if [ "$ns_nonce" != "$SEV_NONCE" ] || [ -z "$CP_NODE" ] || [ -z "$EDGE1" ] || [ -z "$EDGE2" ]; then
  echo "FAIL: namespace $NS or the cluster nodes are not the ones that were deployed (recreated or missing); start the scenario again"
  exit 1
fi

# 2. Collateral: node labels, existing Deployments, existing Services, Cilium.
edge_nodes=$(k get nodes -l role=edge --sort-by=.metadata.name -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)
want_edges=$(printf '%s\n%s\n' "$EDGE1" "$EDGE2" | sort | tr '\n' ' ' | sed 's/ $//')
if [ "$edge_nodes" != "$want_edges" ]; then
  say_fail "node label role=edge must remain on $EDGE1 and $EDGE2 only (currently on: ${edge_nodes:-none})"
fi

untouched phoenix-api "$NS" 2
untouched wren-probe "$NS" 1

api_svc=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}/{.spec.ports[*].targetPort}' 2>/dev/null)
if [ "$api_svc" != "$SEV_NONCE"'|ClusterIP|{"app":"phoenix-api"}|8080/8080' ]; then
  say_fail "Service phoenix-api was changed or recreated (now: ${api_svc:-missing}); it was not to be touched"
fi
int_svc=$(k -n "$NS" get svc phoenix-internal -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.type}{"|"}{.metadata.labels.expose}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}/{.spec.ports[*].targetPort}' 2>/dev/null)
if [ "$int_svc" != "$SEV_NONCE"'|LoadBalancer||{"app":"phoenix-api"}|8080/8080' ]; then
  say_fail "Service phoenix-internal was changed or recreated (now: ${int_svc:-missing}); it must stay untouched with no expose label"
fi
int_vip=$(k -n "$NS" get svc phoenix-internal -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)
if [ -n "$int_vip" ]; then
  say_fail "Service phoenix-internal was assigned external IP $int_vip; ledger-pool must select only Services labelled expose=external"
fi

node_count=$(k get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -c . || true)
cilium_ready=$(k -n kube-system get ds cilium -o jsonpath='{.status.numberReady}' 2>/dev/null)
op_avail=$(k -n kube-system get deploy cilium-operator -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
if [ "${cilium_ready:-0}" -lt "${node_count:-3}" ] || [ "${op_avail:-0}" -lt 1 ]; then
  say_fail "Cilium (ds/cilium ready=${cilium_ready:-0}/${node_count:-3}, deploy/cilium-operator available=${op_avail:-0}) is degraded or missing; it must stay running"
fi
cfg=$(k -n kube-system get cm cilium-config -o jsonpath='{.data.enable-l2-announcements}{"|"}{.data.kube-proxy-replacement}{"|"}{.data.enable-lb-ipam}' 2>/dev/null)
if [ "$cfg" != "true|true|true" ]; then
  say_fail "cilium-config was changed (enable-l2-announcements|kube-proxy-replacement|enable-lb-ipam = ${cfg:-unset}); do not alter Cilium's configuration"
fi

# 3. Service phoenix-edge: LoadBalancer, expose=external, port 80 -> 8080,
#    selecting phoenix-api, with no hardcoded spec.externalIPs.
if ! k -n "$NS" get svc phoenix-edge >/dev/null 2>&1; then
  say_fail "there is no Service named phoenix-edge in $NS"
else
  line=$(k -n "$NS" get svc phoenix-edge -o jsonpath='{.spec.type}{"|"}{.metadata.labels.expose}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}/{.spec.ports[*].targetPort}/{.spec.ports[*].protocol}{"|"}{.spec.externalIPs[*]}' 2>/dev/null)
  IFS='|' read -r svc_type svc_expose svc_sel svc_ports svc_extips <<EOT
$line
EOT
  if [ "$svc_type" != "LoadBalancer" ]; then
    say_fail "Service phoenix-edge must have type LoadBalancer (found: ${svc_type:-unset})"
  fi
  if [ "$svc_expose" != "external" ]; then
    say_fail "Service phoenix-edge must carry label expose=external (found: ${svc_expose:-none})"
  fi
  if [ "$svc_sel" != '{"app":"phoenix-api"}' ]; then
    say_fail "Service phoenix-edge must select only app=phoenix-api (found: ${svc_sel:-none})"
  fi
  case "$svc_ports" in
    80/8080/TCP|80/8080/|80/http/TCP|80/http/) ;;
    *) say_fail "Service phoenix-edge must expose TCP port 80 targeting port 8080 (found port/targetPort/protocol: ${svc_ports:-none})" ;;
  esac
  if [ -n "$svc_extips" ]; then
    say_fail "Service phoenix-edge sets spec.externalIPs ($svc_extips); let Cilium LB-IPAM assign the LoadBalancer IP instead"
  fi
fi

# 4. CiliumLoadBalancerIPPool ledger-pool: sole pool, enabled, blocks strictly
#    inside 198.51.100.240/28, scoped with serviceSelector, no PoolConflict.
pools=$(k get ciliumloadbalancerippools -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -v '^$' || true)
pool_count=$(printf '%s\n' "$pools" | grep -c . || true)
if ! k get ciliumloadbalancerippools ledger-pool >/dev/null 2>&1; then
  say_fail "there is no CiliumLoadBalancerIPPool named ledger-pool"
else
  if [ "$pool_count" -ne 1 ]; then
    say_fail "expected only CiliumLoadBalancerIPPool ledger-pool, found: $(printf '%s' "$pools" | tr '\n' ' ')"
  fi
  p_line=$(k get ciliumloadbalancerippools ledger-pool -o jsonpath='{.spec.disabled}{"|"}{.spec.serviceSelector}{"|"}{.status.conditions[?(@.type=="cilium.io/PoolConflict")].status}' 2>/dev/null)
  IFS='|' read -r p_disabled p_sel p_conflict <<EOT
$p_line
EOT
  if [ "$p_disabled" = "true" ]; then
    say_fail "CiliumLoadBalancerIPPool ledger-pool is disabled (spec.disabled: true)"
  fi
  if [ -z "$p_sel" ] || [ "$p_sel" = "{}" ]; then
    say_fail "CiliumLoadBalancerIPPool ledger-pool has no spec.serviceSelector; scope it to Services labelled expose=external"
  fi
  if [ "$p_conflict" = "True" ]; then
    say_fail "CiliumLoadBalancerIPPool ledger-pool reports cilium.io/PoolConflict=True"
  fi
  blocks=$(k get ciliumloadbalancerippools ledger-pool -o jsonpath='{range .spec.blocks[*]}{.cidr}{"|"}{.start}{"|"}{.stop}{"\n"}{end}' 2>/dev/null || true)
  block_count=0
  block_bad=0
  while IFS='|' read -r b_cidr b_start b_stop; do
    if [ -z "$b_cidr" ] && [ -z "$b_start" ] && [ -z "$b_stop" ]; then continue; fi
    block_count=$(( block_count + 1 ))
    if ! block_in_pool "$b_cidr" "$b_start" "$b_stop"; then
      block_bad=1
    fi
  done <<EOT
$blocks
EOT
  if [ "$block_count" -lt 1 ] || [ "$block_bad" -ne 0 ]; then
    say_fail "CiliumLoadBalancerIPPool ledger-pool spec.blocks must allocate strictly within 198.51.100.240/28 (found: $(printf '%s' "$blocks" | tr '\n' ' '))"
  fi
fi

# 5. CiliumL2AnnouncementPolicy ledger-l2: sole policy, loadBalancerIPs true,
#    interfaces set, nodeSelector scoped to role=edge, serviceSelector scoped
#    to expose=external.
l2s=$(k get ciliuml2announcementpolicies -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -v '^$' || true)
l2_count=$(printf '%s\n' "$l2s" | grep -c . || true)
if ! k get ciliuml2announcementpolicies ledger-l2 >/dev/null 2>&1; then
  say_fail "there is no CiliumL2AnnouncementPolicy named ledger-l2"
else
  if [ "$l2_count" -ne 1 ]; then
    say_fail "expected only CiliumL2AnnouncementPolicy ledger-l2, found: $(printf '%s' "$l2s" | tr '\n' ' ')"
  fi
  l2_line=$(k get ciliuml2announcementpolicies ledger-l2 -o jsonpath='{.spec.loadBalancerIPs}{"|"}{.spec.interfaces}{"|"}{.spec.nodeSelector}{"|"}{.spec.serviceSelector}' 2>/dev/null)
  IFS='|' read -r l2_lb l2_ifaces l2_nodesel l2_svcsel <<EOT
$l2_line
EOT
  if [ "$l2_lb" != "true" ]; then
    say_fail "CiliumL2AnnouncementPolicy ledger-l2 must set spec.loadBalancerIPs: true (found: ${l2_lb:-unset})"
  fi
  if [ -z "$l2_ifaces" ] || [ "$l2_ifaces" = "[]" ]; then
    say_fail "CiliumL2AnnouncementPolicy ledger-l2 must list interface eth0 under spec.interfaces (e.g. [\"^eth0$\"])"
  fi
  case "$l2_nodesel" in
    *'"role":"edge"'*|*'"key":"role"'*'"edge"'*) ;;
    *) say_fail "CiliumL2AnnouncementPolicy ledger-l2 must restrict spec.nodeSelector to nodes labelled role=edge (found: ${l2_nodesel:-none})" ;;
  esac
  case "$l2_svcsel" in
    *'"expose":"external"'*|*'"key":"expose"'*'"external"'*) ;;
    *) say_fail "CiliumL2AnnouncementPolicy ledger-l2 must restrict spec.serviceSelector to Services labelled expose=external (found: ${l2_svcsel:-none})" ;;
  esac
fi

# 6. Live allocation, L2 lease & BPF L2 responder table, and live HTTP over
#    port 80 to the allocated LoadBalancer IP.
vip=""
holder=""
if [ "$fail" -eq 0 ]; then
  ok=0
  http_reply=""
  l2_ok=0
  cp_leaked=0
  int_leaked=""
  for _ in $(seq 1 15); do
    l2_ok=0
    cp_leaked=0
    http_reply=""
    vip=$(k -n "$NS" get svc phoenix-edge -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
    int_leaked=$(k -n "$NS" get svc phoenix-internal -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
    holder=$(k -n kube-system get lease "cilium-l2announce-${NS}.phoenix-edge" -o jsonpath='{.spec.holderIdentity}' 2>/dev/null || true)
    if [ -n "$vip" ] && in_pool_range "$vip" && [ -z "$int_leaked" ] \
      && { [ "$holder" = "$EDGE1" ] || [ "$holder" = "$EDGE2" ]; }; then
      holder_pod=$(cilium_pod_on "$holder")
      cp_pod=$(cilium_pod_on "$CP_NODE")
      if [ -n "$holder_pod" ] && [ -n "$cp_pod" ]; then
        holder_tbl=$(k -n kube-system exec "$holder_pod" -c cilium-agent -- cilium-dbg shell -- db/show l2-announce 2>/dev/null || true)
        cp_tbl=$(k -n kube-system exec "$cp_pod" -c cilium-agent -- cilium-dbg shell -- db/show l2-announce 2>/dev/null || true)
        if printf '%s\n' "$holder_tbl" | awk -v ip="$vip" '$1 == ip && $2 == "eth0" { found=1 } END { exit !found }'; then
          l2_ok=1
        fi
        if printf '%s\n' "$cp_tbl" | awk -v ip="$vip" '$1 == ip { found=1 } END { exit !found }'; then
          cp_leaked=1
        fi
      fi
      if [ "$l2_ok" -eq 1 ] && [ "$cp_leaked" -eq 0 ]; then
        http_reply=$(k -n "$NS" exec deploy/wren-probe -- curl -sS --max-time 3 "http://$vip/hostname" 2>/dev/null || true)
        case "$http_reply" in
          phoenix-api-*) ok=1; break ;;
        esac
      fi
    fi
    sleep 3
  done

  if [ "$ok" -ne 1 ]; then
    if [ -z "$vip" ]; then
      say_fail "Service phoenix-edge has no external IP assigned yet (status.loadBalancer.ingress is empty)"
    elif ! in_pool_range "$vip"; then
      say_fail "Service phoenix-edge received IP $vip, which is outside 198.51.100.240/28"
    fi
    if [ -n "$int_leaked" ]; then
      say_fail "Service phoenix-internal was assigned external IP $int_leaked; only expose=external Services may use ledger-pool"
    fi
    if [ -z "$holder" ]; then
      say_fail "no node holds the L2 announcement Lease cilium-l2announce-${NS}.phoenix-edge in kube-system"
    elif [ "$holder" != "$EDGE1" ] && [ "$holder" != "$EDGE2" ]; then
      say_fail "L2 announcement Lease is held by $holder instead of an edge node ($EDGE1 or $EDGE2)"
    elif [ "$l2_ok" -ne 1 ]; then
      say_fail "Cilium on $holder is not announcing $vip on eth0 (check spec.interfaces and cilium-dbg shell -- db/show l2-announce)"
    fi
    if [ "$cp_leaked" -ne 0 ]; then
      say_fail "control-plane node $CP_NODE is announcing $vip over L2; restrict ledger-l2 to role=edge nodes"
    fi
    if [ "$l2_ok" -eq 1 ] && [ "$cp_leaked" -eq 0 ]; then
      case "$http_reply" in
        phoenix-api-*) ;;
        *) say_fail "http://$vip/hostname from wren-probe did not reach a phoenix-api pod (got: ${http_reply:-no reply})" ;;
      esac
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-edge is assigned $vip from 198.51.100.240/28, announced on eth0 by $holder, answers HTTP on port 80, and phoenix-internal stays pending"

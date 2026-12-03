#!/usr/bin/env bash
# Grades k8s/networking/multi-interface-pod. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - removing or scaling down Multus (kube-multus-ds / CRD)
#   - editing phoenix-web's command to drop --interface net1 or call phoenix-api:8080
#   - attaching phoenix-web to storage-peer or editing storage-peer / phoenix-api
#   - wrong NAD name, wrong CNI plugin/IPAM, wrong subnet, or wrong IP range
#   - deleting and recreating Deployment phoenix-web instead of editing in place
#   - adding extra NetworkAttachmentDefinitions in ledger
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR" || exit 2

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
from_manifest() {
  kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null
}
rolled_out() {
  kubectl -n "$2" rollout status "deploy/$1" --timeout=45s >/dev/null 2>&1 || return 1
  local line want updated available total
  line=$(k -n "$2" get deploy "$1" -o jsonpath='{.spec.replicas}{"|"}{.status.updatedReplicas}{"|"}{.status.availableReplicas}{"|"}{.status.replicas}' 2>/dev/null)
  IFS='|' read -r want updated available total <<EOT
$line
EOT
  [ -n "$want" ] && [ "$updated" = "$want" ] && [ "$available" = "$want" ] && [ "$total" = "$want" ]
}
live_pod() {
  local rows count name phase owner
  rows=$(k -n "$NS" get pods -l "app=$1" -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"|"}{.status.phase}{"|"}{.metadata.ownerReferences[?(@.controller==true)].kind}{"\n"}{end}' 2>/dev/null | grep '^|')
  count=$(printf '%s\n' "$rows" | grep -c .)
  if [ "$count" -ne 1 ]; then
    return 0
  fi
  IFS='|' read -r _ name phase owner <<EOT
$rows
EOT
  if [ "$phase" = "Running" ] && [ "$owner" = "ReplicaSet" ]; then
    printf '%s' "$name"
  fi
}

# 1. Multus collateral is intact.
m_line=$(k -n kube-system get ds kube-multus-ds -o jsonpath='{.status.numberReady}{"|"}{.status.desiredNumberScheduled}' 2>/dev/null)
IFS='|' read -r m_ready m_desired <<EOT
$m_line
EOT
if [ "${m_ready:-0}" -lt 1 ] || [ "${m_ready:-0}" != "${m_desired:-0}" ]; then
  say_fail "Multus (DaemonSet kube-multus-ds in kube-system) has ${m_ready:-0} of ${m_desired:-0} pods ready; it must stay running"
fi
if ! k get crd network-attachment-definitions.k8s.cni.cncf.io -o name >/dev/null 2>&1; then
  say_fail "CRD network-attachment-definitions.k8s.cni.cncf.io is missing; Multus must stay installed"
fi

# 2. Untouched collateral: namespace, phoenix-api Deployment & Service, and
#    the pre-existing storage-peer NetworkAttachmentDefinition.
ns_marks=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/storage-peer}' 2>/dev/null)
ns_nonce=${ns_marks%%|*}
peer_hash=${ns_marks##*|}
if [ "$ns_nonce" != "$SEV_NONCE" ] || [ -z "$peer_hash" ]; then
  say_fail "namespace $NS is not the one that was deployed (recreated or missing)"
fi

untouched phoenix-api "$NS" 1
svc=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$svc" != 'ClusterIP|{"app":"phoenix-api"}|8080' ]; then
  say_fail "Service phoenix-api in $NS was changed (now: ${svc:-missing})"
fi

peer_meta=$(k -n "$NS" get net-attach-def storage-peer -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}' 2>/dev/null)
IFS='|' read -r peer_nonce peer_gen <<EOT
$peer_meta
EOT
peer_cfg=$(k -n "$NS" get net-attach-def storage-peer -o jsonpath='{.spec.config}' 2>/dev/null)
if [ "$peer_nonce" != "$SEV_NONCE" ]; then
  say_fail "NetworkAttachmentDefinition storage-peer in $NS is missing or was recreated; leave it untouched"
elif [ "$peer_gen" != "1" ] || { [ -n "$peer_hash" ] && [ "$(sha256_of "$SEV_NONCE:$peer_cfg")" != "$peer_hash" ]; }; then
  say_fail "NetworkAttachmentDefinition storage-peer in $NS was edited; leave it untouched and create ledger-storage-net"
fi

# 3. NetworkAttachmentDefinition ledger-storage-net exists with the required
#    ptp + host-local config and no extra NADs in ledger.
other_nads=$(k -n "$NS" get net-attach-def -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" && $0 != "storage-peer" && $0 != "ledger-storage-net" { printf "%s ", $0 }')
if [ -n "$other_nads" ]; then
  say_fail "extra NetworkAttachmentDefinition object(s) present in $NS (${other_nads% }); only storage-peer and ledger-storage-net belong there"
fi

if ! k -n "$NS" get net-attach-def ledger-storage-net >/dev/null 2>&1; then
  say_fail "there is no NetworkAttachmentDefinition ledger-storage-net in $NS"
else
  nad_cfg=$(k -n "$NS" get net-attach-def ledger-storage-net -o jsonpath='{.spec.config}' 2>/dev/null)
  compact=$(printf '%s' "$nad_cfg" | tr -d ' \t\n\r')
  case "$compact" in
    *'"cniVersion":"0.3.1"'*) ;;
    *) say_fail "NetworkAttachmentDefinition ledger-storage-net must set cniVersion 0.3.1" ;;
  esac
  case "$compact" in
    *'"type":"ptp"'*) ;;
    *) say_fail "NetworkAttachmentDefinition ledger-storage-net must use CNI plugin type ptp" ;;
  esac
  case "$compact" in
    *'"type":"host-local"'*) ;;
    *) say_fail "NetworkAttachmentDefinition ledger-storage-net must use host-local IPAM" ;;
  esac
  case "$compact" in
    *'"subnet":"192.168.50.0/24"'*) ;;
    *) say_fail "NetworkAttachmentDefinition ledger-storage-net must use subnet 192.168.50.0/24" ;;
  esac
  case "$compact" in
    *'"rangeStart":"192.168.50.20"'*'"rangeEnd":"192.168.50.50"'*|*'"rangeEnd":"192.168.50.50"'*'"rangeStart":"192.168.50.20"'*) ;;
    *) say_fail "NetworkAttachmentDefinition ledger-storage-net must configure rangeStart 192.168.50.20 and rangeEnd 192.168.50.50" ;;
  esac
fi

# 4. Deployment phoenix-web edited in place: same identity, image, command,
#    and replica count, with pod template annotation attaching ledger-storage-net.
web_line=$(k -n "$NS" get deploy phoenix-web -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}{.spec.template.spec.containers[*].name}{"|"}{.spec.template.spec.containers[*].image}' 2>/dev/null)
IFS='|' read -r web_nonce web_replicas web_names web_images <<EOT
$web_line
EOT
ref_image=$(from_manifest manifests/20-phoenix-web.yaml '{.spec.template.spec.containers[0].image}')
ref_cmd=$(from_manifest manifests/20-phoenix-web.yaml '{.spec.template.spec.containers[0].command[2]}')
if [ -z "$ref_image" ] || [ -z "$ref_cmd" ]; then
  echo "check: could not read reference phoenix-web fields from manifests/20-phoenix-web.yaml" >&2
  exit 2
fi
if [ "$web_nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-web in $NS is not the one that was deployed (recreated or missing); edit it in place"
fi
if [ "$web_replicas" != "1" ] || [ "$web_names" != "client" ] || [ "$web_images" != "$ref_image" ]; then
  say_fail "Deployment phoenix-web's replicas or containers were changed (replicas=${web_replicas:-0}, containers=${web_names:-none}, images=${web_images:-none})"
fi
live_cmd=$(k -n "$NS" get deploy phoenix-web -o jsonpath='{.spec.template.spec.containers[0].command[2]}' 2>/dev/null)
if [ "$live_cmd" != "$ref_cmd" ]; then
  say_fail "Deployment phoenix-web's command was changed; keep the client command unchanged and attach net1 instead"
fi

web_nets=$(k -n "$NS" get deploy phoenix-web -o jsonpath='{.spec.template.metadata.annotations.k8s\.v1\.cni\.cncf\.io/networks}' 2>/dev/null)
compact_nets=$(printf '%s' "$web_nets" | tr -d ' \t\n\r')
case "$compact_nets" in
  "ledger-storage-net"|"ledger/ledger-storage-net"|"ledger-storage-net@net1"|"ledger/ledger-storage-net@net1"|*'"name":"ledger-storage-net"'*)
    case "$compact_nets" in
      *storage-peer*) say_fail "Deployment phoenix-web must attach ledger-storage-net, not storage-peer" ;;
    esac ;;
  "")
    say_fail "Deployment phoenix-web has no k8s.v1.cni.cncf.io/networks pod template annotation" ;;
  *)
    say_fail "Deployment phoenix-web k8s.v1.cni.cncf.io/networks annotation does not attach ledger-storage-net (got: $web_nets)" ;;
esac

# 5. Live pod checks: rollout complete, Multus network-status, kernel net1 and
#    eth0 addresses, live HTTP traffic over both interfaces, and caller log.
if ! rolled_out phoenix-api "$NS"; then
  say_fail "Deployment phoenix-api in $NS is not rolled out and available"
fi
if ! rolled_out phoenix-web "$NS"; then
  say_fail "Deployment phoenix-web in $NS is not rolled out and available"
fi

api_pod=$(live_pod phoenix-api)
web_pod=$(live_pod phoenix-web)
if [ -z "$api_pod" ]; then
  say_fail "expected one Running ReplicaSet-owned phoenix-api pod in $NS"
fi
if [ -z "$web_pod" ]; then
  say_fail "expected one Running ReplicaSet-owned phoenix-web pod in $NS"
fi

if [ -n "$web_pod" ]; then
  net_status=$(k -n "$NS" get pod "$web_pod" -o jsonpath='{.metadata.annotations.k8s\.v1\.cni\.cncf\.io/network-status}' 2>/dev/null)
  compact_status=$(printf '%s' "$net_status" | tr -d ' \t\n\r')
  case "$compact_status" in
    *'"interface":"eth0"'*) ;;
    *) say_fail "phoenix-web pod $web_pod network-status does not report primary interface eth0" ;;
  esac
  case "$compact_status" in
    *'"name":"ledger/ledger-storage-net"'*'"interface":"net1"'*|*'"interface":"net1"'*'"name":"ledger/ledger-storage-net"'*) ;;
    *) say_fail "phoenix-web pod $web_pod network-status does not report ledger/ledger-storage-net attached as net1" ;;
  esac
  case "$compact_status" in
    *'"interface":"net2"'*) say_fail "phoenix-web pod $web_pod has extra interfaces attached beyond eth0 and net1" ;;
  esac

  eth0_out=$(k -n "$NS" exec "$web_pod" -- ip -4 -o addr show dev eth0 2>/dev/null)
  eth0_cidr=$(printf '%s\n' "$eth0_out" | awk '{for (i=1; i<=NF; i++) if ($i=="inet") { print $(i+1); exit }}')
  case "$eth0_cidr" in
    ""|192.168.50.*)
      say_fail "phoenix-web pod $web_pod does not have a valid primary eth0 IPv4 address outside 192.168.50.0/24 (got: ${eth0_cidr:-none})" ;;
  esac

  net1_out=$(k -n "$NS" exec "$web_pod" -- ip -4 -o addr show dev net1 2>/dev/null)
  net1_cidr=$(printf '%s\n' "$net1_out" | awk '{for (i=1; i<=NF; i++) if ($i=="inet") { print $(i+1); exit }}')
  net1_ok=0
  case "$net1_cidr" in
    192.168.50.*/24)
      last=${net1_cidr#192.168.50.}
      last=${last%/24}
      case "$last" in
        *[!0-9]*|"") ;;
        *)
          if [ "$last" -ge 20 ] && [ "$last" -le 50 ]; then
            net1_ok=1
          fi ;;
      esac ;;
  esac
  if [ "$net1_ok" -ne 1 ]; then
    say_fail "phoenix-web pod $web_pod net1 does not have an IPv4 address in 192.168.50.20-192.168.50.50/24 (got: ${net1_cidr:-none})"
  fi

  if [ -n "$api_pod" ]; then
    net1_resp=$(k -n "$NS" exec "$web_pod" -- curl -fsS --max-time 5 --interface net1 http://192.168.50.10:8080/hostname 2>/dev/null)
    if [ "$net1_resp" != "$api_pod" ]; then
      say_fail "HTTP over net1 from phoenix-web to 192.168.50.10:8080 did not reach phoenix-api ($api_pod; got: ${net1_resp:-no response})"
    fi
    eth0_resp=$(k -n "$NS" exec "$web_pod" -- curl -fsS --max-time 5 --interface eth0 http://phoenix-api:8080/hostname 2>/dev/null)
    if [ "$eth0_resp" != "$api_pod" ]; then
      say_fail "HTTP over primary eth0 from phoenix-web to phoenix-api:8080 did not reach phoenix-api ($api_pod; got: ${eth0_resp:-no response})"
    fi
  fi

  log_ok=0
  last_log=""
  for _ in 1 2 3 4 5; do
    last_log=$(k -n "$NS" logs "$web_pod" --tail=3 2>/dev/null)
    if printf '%s\n' "$last_log" | grep 'primary=ok storage=ok' >/dev/null; then
      log_ok=1
      break
    fi
    sleep 3
  done
  if [ "$log_ok" -ne 1 ]; then
    say_fail "phoenix-web is not logging primary=ok storage=ok (latest: $(printf '%s' "$last_log" | tail -n 1))"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: ledger-storage-net attached as net1 ($net1_cidr) on phoenix-web alongside eth0 ($eth0_cidr), reaching phoenix-api over both interfaces"

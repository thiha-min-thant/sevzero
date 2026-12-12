#!/usr/bin/env bash
# Grades k8s/networking/fix-node-route-drop. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; runs on the host with kubectl only,
# written for bash 3.2.
#
# Rejects:
#   - deleting/restarting phoenix-api pod to dodge the /32 blackhole route
#   - flushing the routing table or removing the standing 198.51.100.0/24
#     blackhole route or the worker pod CIDR route
#   - editing, scaling, or recreating any Deployment or Service
#   - leaving debug pods (node-debugger-* or unexpected hostNetwork pods) behind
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
hash_uid() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$1" "$SEV_NONCE" | sha256sum)
  else
    digest=$(printf '%s:%s' "$1" "$SEV_NONCE" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}

ns_hashes=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/api-deploy-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/api-svc-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/archive-deploy-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/archive-svc-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/web-deploy-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/api-pod-hash}{"|"}{.metadata.annotations.ledger\.internal/worker-cidr}' 2>/dev/null || true)
IFS='|' read -r want_api_d want_api_s want_arc_d want_arc_s want_web_d want_api_pod worker_cidr <<EOT
$ns_hashes
EOT

untouched_deploy() {
  local name=$1 want_hash=$2 want_reps=$3 line uid gen reps avail
  line=$(k -n "$NS" get deploy "$name" -o jsonpath='{.metadata.uid}{"|"}{.metadata.generation}{"|"}{.spec.replicas}{"|"}{.status.availableReplicas}' 2>/dev/null || true)
  IFS='|' read -r uid gen reps avail <<EOT
$line
EOT
  if [ -z "$want_hash" ] || [ -z "$uid" ] || [ "$(hash_uid "$uid")" != "$want_hash" ]; then
    say_fail "Deployment $name in $NS was recreated or is missing; leave it untouched"
  elif [ "$gen" != "1" ]; then
    say_fail "Deployment $name in $NS was edited (generation ${gen:-unset}); leave it untouched"
  elif [ "$reps" != "$want_reps" ] || [ "${avail:-0}" != "$want_reps" ]; then
    say_fail "Deployment $name in $NS has ${avail:-0} of ${reps:-0} replicas available; expected $want_reps"
  fi
}

untouched_svc() {
  local name=$1 want_hash=$2 line uid svc_type sel ports
  line=$(k -n "$NS" get svc "$name" -o jsonpath='{.metadata.uid}{"|"}{.spec.type}{"|"}{.spec.selector}{"|"}{range .spec.ports[*]}{.protocol}/{.port}/{.targetPort},{end}' 2>/dev/null || true)
  IFS='|' read -r uid svc_type sel ports <<EOT
$line
EOT
  if [ -z "$want_hash" ] || [ -z "$uid" ] || [ "$(hash_uid "$uid")" != "$want_hash" ]; then
    say_fail "Service $name in $NS was recreated or is missing; leave it untouched"
  elif [ "$svc_type" != "ClusterIP" ] || [ "$sel" != "{\"app\":\"$name\"}" ]; then
    say_fail "Service $name in $NS was modified; leave it untouched"
  else
    case "$ports" in
      'TCP/8080/8080,'|'TCP/8080/http,') ;;
      *) say_fail "Service $name in $NS ports were modified ($ports); leave it untouched" ;;
    esac
  fi
}

# 1. Collateral: workloads, Services, and kube-proxy DaemonSet are intact.
kp_line=$(k -n kube-system get ds kube-proxy -o jsonpath='{.status.numberReady}{"|"}{.status.desiredNumberScheduled}' 2>/dev/null || true)
IFS='|' read -r kp_ready kp_desired <<EOT
$kp_line
EOT
if [ "${kp_ready:-0}" -lt 2 ] || [ "${kp_ready:-0}" != "${kp_desired:-0}" ]; then
  say_fail "kube-proxy DaemonSet in kube-system has ${kp_ready:-0} of ${kp_desired:-0} pods ready; it must stay healthy"
fi

untouched_deploy phoenix-api "$want_api_d" 1
untouched_deploy phoenix-archive "$want_arc_d" 1
untouched_deploy phoenix-web "$want_web_d" 1
untouched_svc phoenix-api "$want_api_s"
untouched_svc phoenix-archive "$want_arc_s"

# 2. The original phoenix-api pod was not deleted, restarted, or replaced.
api_svc_ip=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)
api_pod_line=$(k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"|"}{.metadata.uid}{"|"}{.status.phase}{"|"}{.status.podIP}{"|"}{.status.containerStatuses[0].restartCount}{"|"}{.metadata.ownerReferences[?(@.controller==true)].kind}{"\n"}{end}' 2>/dev/null | grep '^|' || true)
api_count=$(printf '%s\n' "$api_pod_line" | awk 'NF {n++} END {print n+0}')
api_pod=""
api_pod_ip=""
if [ "$api_count" -ne 1 ]; then
  say_fail "expected one Running phoenix-api pod in $NS (found $api_count)"
else
  IFS='|' read -r _ api_pod api_uid api_phase api_pod_ip api_restarts api_owner <<EOT
$api_pod_line
EOT
  if [ "$api_phase" != "Running" ] || [ "$api_owner" != "ReplicaSet" ]; then
    say_fail "phoenix-api pod $api_pod is not a Running ReplicaSet-owned pod (phase=${api_phase:-unknown}, owner=${api_owner:-none})"
  elif [ "${api_restarts:-0}" != "0" ]; then
    say_fail "phoenix-api pod $api_pod was restarted (restartCount=$api_restarts); fix the node route without restarting workloads"
  elif [ -z "$want_api_pod" ] || [ "$(hash_uid "$api_uid:$api_pod_ip:$api_svc_ip")" != "$want_api_pod" ]; then
    say_fail "phoenix-api pod or Service IP changed (pod=$api_pod ip=$api_pod_ip); remove the stray route instead of recreating the pod"
  fi
fi

# 3. No leftover debug pods in ledger or any other namespace.
ledger_extra=$(k -n "$NS" get pods -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"|"}{.metadata.labels.app}{"\n"}{end}' 2>/dev/null | grep '^|' | awk -F'|' '$3 != "phoenix-api" && $3 != "phoenix-archive" && $3 != "phoenix-web" { printf "%s ", $2 }' || true)
if [ -n "$ledger_extra" ]; then
  say_fail "extra pod(s) left in $NS (${ledger_extra% }); remove debug pods before running sev check"
fi

stray_debug=""
all_pods=$(k get pods --all-namespaces -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.namespace}{"|"}{.metadata.name}{"|"}{.spec.hostNetwork}{"\n"}{end}' 2>/dev/null | grep '^|' || true)
while IFS='|' read -r _ pns pname hnet; do
  [ -n "$pname" ] || continue
  case "$pname" in
    node-debugger-*|wren-route-setup)
      stray_debug="$stray_debug $pns/$pname"
      continue ;;
  esac
  if [ "$hnet" = "true" ]; then
    if [ "$pns" != "kube-system" ]; then
      stray_debug="$stray_debug $pns/$pname"
    else
      case "$pname" in
        etcd-*|kube-apiserver-*|kube-controller-manager-*|kube-scheduler-*|kube-proxy-*|kindnet-*|wren-node-agent) ;;
        *) stray_debug="$stray_debug $pns/$pname" ;;
      esac
    fi
  fi
done <<EOT
$all_pods
EOT
if [ -n "$stray_debug" ]; then
  say_fail "debug or unexpected hostNetwork pod(s) still present (${stray_debug# }); delete them before running sev check"
fi

# 4. Inspect control-plane node routing table read-only via wren-node-agent.
cp_node=$(k get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
routes=$(k -n kube-system exec wren-node-agent -- ip route show 2>/dev/null || true)
if [ -z "$routes" ]; then
  say_fail "could not read routing table on ${cp_node:-control-plane} via kube-system/pod/wren-node-agent (do not delete wren-node-agent)"
else
  if [ -n "$api_pod_ip" ]; then
    pod_re=$(printf '%s' "$api_pod_ip" | sed 's/\./\\./g')
    if printf '%s\n' "$routes" | grep -E "^blackhole[[:space:]]+${pod_re}(/32)?([[:space:]]|$)" >/dev/null; then
      say_fail "stray blackhole route for phoenix-api pod IP $api_pod_ip is still present on $cp_node"
    fi
  fi
  if ! printf '%s\n' "$routes" | grep -E '^blackhole[[:space:]]+198\.51\.100\.0/24([[:space:]]|$)' >/dev/null; then
    say_fail "standing platform blackhole route 198.51.100.0/24 is missing on $cp_node; delete only the offending /32 route"
  fi
  if [ -n "$worker_cidr" ]; then
    cidr_re=$(printf '%s' "$worker_cidr" | sed 's/\./\\./g')
    if ! printf '%s\n' "$routes" | grep -E "^${cidr_re}[[:space:]]+via[[:space:]]+" >/dev/null; then
      say_fail "worker pod CIDR route ($worker_cidr) is missing on $cp_node"
    fi
  fi
fi

# 5. Live connectivity: phoenix-web's last three probe rounds reach both
#    phoenix-api and phoenix-archive.
if [ "$fail" -eq 0 ]; then
  web_ok=0
  last_line=""
  for _ in $(seq 1 12); do
    tail_logs=$(k -n "$NS" logs deploy/phoenix-web --tail=3 2>/dev/null || true)
    good=0
    total=0
    while IFS= read -r l; do
      [ -n "$l" ] || continue
      total=$(( total + 1 ))
      last_line=$l
      if printf '%s\n' "$l" | grep -E 'api=ok\(phoenix-api-[a-z0-9-]+\) archive=ok\(phoenix-archive-[a-z0-9-]+\)$' >/dev/null; then
        good=$(( good + 1 ))
      fi
    done <<EOT
$tail_logs
EOT
    if [ "$total" -eq 3 ] && [ "$good" -eq 3 ]; then
      web_ok=1
      break
    fi
    sleep 2
  done
  if [ "$web_ok" -ne 1 ]; then
    say_fail "phoenix-web's last three probe rounds did not all succeed on both phoenix-api and phoenix-archive; latest line: ${last_line:-none}"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: stray blackhole route removed on $cp_node with standing 198.51.100.0/24 and worker pod CIDR routes intact; phoenix-web reaches both phoenix-api and phoenix-archive"

#!/usr/bin/env bash
# Grades k8s/control-plane/ha-control-plane. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - copying or symlinking /etc/kubernetes/controller-manager.conf to
#     controller-manager.config on control-plane3 instead of fixing the manifest
#   - deleting /etc/kubernetes/manifests/kube-controller-manager.yaml on
#     control-plane3 to hide the CrashLooping pod
#   - deleting or cordoning control-plane3
#   - recreating namespace ledger or modifying Deployment phoenix-api
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_CLUSTER:?SEV_CLUSTER must be set}"

NS=ledger
CP1="${SEV_CLUSTER}-control-plane"
CP2="${SEV_CLUSTER}-control-plane2"
CP3="${SEV_CLUSTER}-control-plane3"
KCM3="kube-controller-manager-${CP3}"
ETCD1="etcd-${CP1}"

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

# 1. Collateral: namespace ledger and Deployment phoenix-api are untouched.
ns_marks=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/kcm3-cmd}' 2>/dev/null)
IFS='|' read -r ns_nonce want_cmd_seal <<EOT
$ns_marks
EOT
if [ "$ns_nonce" != "$SEV_NONCE" ] || [ -z "$want_cmd_seal" ]; then
  say_fail "namespace $NS is not the one that was there (recreated or missing)"
fi

dep_line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}{"|"}{.status.availableReplicas}' 2>/dev/null)
IFS='|' read -r dep_nonce dep_gen dep_rep dep_avail <<EOT
$dep_line
EOT
if [ "$dep_nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-api in $NS is not the one that was deployed (recreated or missing); leave it untouched"
elif [ "$dep_gen" != "2" ]; then
  say_fail "Deployment phoenix-api in $NS was edited after it was deployed (generation ${dep_gen:-unset}); leave it untouched"
elif [ "$dep_rep" != "2" ] || [ "$dep_avail" != "2" ]; then
  say_fail "Deployment phoenix-api in $NS is not running 2 available replicas (spec=${dep_rep:-0}, available=${dep_avail:-0})"
fi

# 2. All 3 control-plane nodes are Ready.
for node in "$CP1" "$CP2" "$CP3"; do
  ready=$(k get node "$node" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  if [ "$ready" != "True" ]; then
    say_fail "control-plane node $node is not Ready (Ready=${ready:-missing})"
  fi
done

# 3. All 3 replicas of kube-apiserver, kube-controller-manager, kube-scheduler,
#    and etcd are present in kube-system and Ready, with no extra impostors.
for comp in kube-apiserver kube-controller-manager kube-scheduler etcd; do
  count=$(k get pods -A -l "component=$comp" -o jsonpath='{range .items[*]}{.metadata.namespace}{"/"}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -c . || true)
  if [ "$count" -ne 3 ]; then
    say_fail "expected exactly 3 $comp pods across the 3 control-plane nodes, found $count"
  fi
  for node in "$CP1" "$CP2" "$CP3"; do
    pod="${comp}-${node}"
    pod_ready=$(k -n kube-system get pod "$pod" -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null || true)
    if [ "$pod_ready" != "true" ]; then
      say_fail "static pod kube-system/$pod is not Ready (ready=${pod_ready:-missing}); inspect it with 'sev shell --node ${node#"${SEV_CLUSTER}-"}'"
    fi
  done
done

# 4. Repaired in place: kube-controller-manager on control-plane3 runs with its
#    exact original flags and no decoy /etc/kubernetes/controller-manager.config exists.
if [ -n "$want_cmd_seal" ]; then
  cur_cmd=$(k -n kube-system get pod "$KCM3" -o jsonpath='{.spec.containers[0].command}' 2>/dev/null || true)
  if [ "$(sha256_of "$SEV_NONCE:$cur_cmd")" != "$want_cmd_seal" ]; then
    say_fail "kube-controller-manager on $CP3 does not run with its original flags; fix --kubeconfig in /etc/kubernetes/manifests/kube-controller-manager.yaml"
  fi
fi
if docker exec "$CP3" test -e /etc/kubernetes/controller-manager.config </dev/null 2>/dev/null; then
  say_fail "decoy file /etc/kubernetes/controller-manager.config exists on $CP3; remove it and fix /etc/kubernetes/manifests/kube-controller-manager.yaml instead"
fi

# 5. All 3 etcd members are started and healthy in the etcd cluster.
members=$(k -n kube-system exec "$ETCD1" -- etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  member list </dev/null 2>&1 || true)
started_count=$(printf '%s\n' "$members" | grep -c ', started, ' || true)
if [ "$started_count" -ne 3 ]; then
  say_fail "expected 3 started etcd members, found $started_count"
else
  for node in "$CP1" "$CP2" "$CP3"; do
    case "$members" in
      *", started, ${node},"*) ;;
      *) say_fail "etcd member $node is not listed as started in 'etcdctl member list'" ;;
    esac
  done
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: all 3 control-plane nodes, static pods, and etcd members are healthy, and phoenix-api is untouched"

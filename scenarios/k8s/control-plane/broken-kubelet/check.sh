#!/usr/bin/env bash
# Grades k8s/control-plane/broken-kubelet. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - copying or symlinking /var/lib/kubelet/config.yaml to config.yml
#     instead of fixing 10-kubeadm.conf
#   - editing Deployment phoenix-api (e.g. removing worker affinity) or
#     untainting control-plane to run pods there while worker stays NotReady
#   - deleting the worker Node object
#   - recreating namespace ledger or Deployment phoenix-api
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_CLUSTER:?SEV_CLUSTER must be set}"

NS=ledger
WORKER="${SEV_CLUSTER}-worker"
UNIT_DROPIN="/etc/systemd/system/kubelet.service.d/10-kubeadm.conf"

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
ns_marks=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/kubelet-unit}' 2>/dev/null)
IFS='|' read -r ns_nonce want_unit_seal <<EOT
$ns_marks
EOT
if [ "$ns_nonce" != "$SEV_NONCE" ] || [ -z "$want_unit_seal" ]; then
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
elif [ "$dep_rep" != "2" ]; then
  say_fail "Deployment phoenix-api in $NS was scaled to ${dep_rep:-0} replicas; it runs 2"
fi

# 2. Worker node is Ready in the Kubernetes API.
worker_ready=$(k get node "$WORKER" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
if [ "$worker_ready" != "True" ]; then
  say_fail "worker node $WORKER is not Ready (Ready=${worker_ready:-missing}); use 'sev shell --node worker' to diagnose and repair kubelet"
fi

# 3. kubelet systemd service is active on the worker node.
kubelet_state=$(docker exec "$WORKER" systemctl is-active kubelet </dev/null 2>/dev/null || true)
if [ "$kubelet_state" != "active" ]; then
  say_fail "kubelet on $WORKER is not active (state=${kubelet_state:-unknown}); check 'systemctl status kubelet' and 'journalctl -u kubelet'"
fi

# 4. Repaired in place: 10-kubeadm.conf matches original config and no decoy
#    /var/lib/kubelet/config.yml workaround exists.
if [ -n "$want_unit_seal" ]; then
  cur_unit=$(docker exec "$WORKER" cat "$UNIT_DROPIN" </dev/null 2>/dev/null || true)
  if [ "$(sha256_of "$SEV_NONCE:$cur_unit")" != "$want_unit_seal" ]; then
    say_fail "kubelet drop-in $UNIT_DROPIN on $WORKER does not match its original configuration; fix the --config path back to /var/lib/kubelet/config.yaml"
  fi
fi
if docker exec "$WORKER" test -e /var/lib/kubelet/config.yml </dev/null 2>/dev/null; then
  say_fail "decoy file /var/lib/kubelet/config.yml exists on $WORKER; remove it and fix $UNIT_DROPIN instead"
fi

# 5. phoenix-api has 2 Ready pods running on the worker node.
if [ "$dep_avail" != "2" ]; then
  say_fail "Deployment phoenix-api in $NS has ${dep_avail:-0}/2 available replicas"
fi
ready_on_worker=$(k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.spec.nodeName}{"|"}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null | grep -c "^${WORKER}|True$" || true)
if [ "$ready_on_worker" -ne 2 ]; then
  say_fail "expected 2 Ready phoenix-api pods on $WORKER, found $ready_on_worker"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: kubelet is active on $WORKER, the node is Ready, and phoenix-api is healthy on $WORKER"

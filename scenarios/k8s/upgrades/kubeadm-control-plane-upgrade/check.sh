#!/usr/bin/env bash
set -uo pipefail

export KUBECONFIG=/etc/kubernetes/admin.conf

FAIL=0
say_fail() {
  echo "FAIL: $*"
  FAIL=1
}

instance_of() {
  printf '%s:k8s/upgrades/kubeadm-control-plane-upgrade' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

# 1. Host CLI and kubelet binaries must be upgraded to v1.35.*
kubeadm_ver=$(kubeadm version -o short 2>/dev/null || true)
if [[ "$kubeadm_ver" != v1.35.* ]]; then
  say_fail "kubeadm must be upgraded to v1.35.* (got '${kubeadm_ver:-missing}')"
fi

kubectl_ver=$(kubectl version --client -o json 2>/dev/null | awk -F'"' '/gitVersion/{print $4; exit}' || true)
if [[ "$kubectl_ver" != v1.35.* ]]; then
  say_fail "kubectl client must be upgraded to v1.35.* (got '${kubectl_ver:-missing}')"
fi

kubelet_bin_ver=$(kubelet --version 2>/dev/null | awk '{print $2}' || true)
if [[ "$kubelet_bin_ver" != v1.35.* ]]; then
  say_fail "kubelet binary must be upgraded to v1.35.* (got '${kubelet_bin_ver:-missing}')"
fi

# 2. Control-plane API server must be serving v1.35.*
server_ver=$(kubectl version -o json 2>/dev/null | awk '/"serverVersion"/{f=1} f && /"gitVersion"/{gsub(/[", ]/, "", $2); print $2; exit}' || true)
if [[ "$server_ver" != v1.35.* ]]; then
  say_fail "kube-apiserver must serve v1.35.* (got '${server_ver:-unreachable}')"
fi

# 3. Node must be Ready, schedulable (not cordoned), and reporting kubelet v1.35.*
node_name=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
if [[ -z "$node_name" ]]; then
  say_fail "no Kubernetes node found"
else
  node_ready=$(kubectl get node "$node_name" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  node_unsched=$(kubectl get node "$node_name" -o jsonpath='{.spec.unschedulable}' 2>/dev/null || true)
  node_kver=$(kubectl get node "$node_name" -o jsonpath='{.status.nodeInfo.kubeletVersion}' 2>/dev/null || true)
  if [[ "$node_ready" != "True" ]]; then
    say_fail "node $node_name is not Ready (status=${node_ready:-unknown})"
  fi
  if [[ "$node_unsched" == "true" ]]; then
    say_fail "node $node_name is still cordoned (run kubectl uncordon $node_name)"
  fi
  if [[ "$node_kver" != v1.35.* ]]; then
    say_fail "node $node_name kubeletVersion is '${node_kver:-unknown}', want v1.35.* (restart kubelet after upgrading)"
  fi
fi

# 4. Control-plane static pod manifests must be on v1.35.*
for comp in kube-apiserver kube-controller-manager kube-scheduler; do
  manifest="/etc/kubernetes/manifests/${comp}.yaml"
  if [[ ! -f "$manifest" ]]; then
    say_fail "static pod manifest $manifest is missing"
  elif ! grep -E 'image:.*:v1\.35\.' "$manifest" >/dev/null 2>&1; then
    say_fail "$manifest image is not upgraded to v1.35.*"
  fi
done

# 5. Collateral workload ledger/phoenix-api must remain Available with original session annotation
ns_inst=$(kubectl get ns ledger -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null || true)
dep_inst=$(kubectl -n ledger get deploy phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null || true)
dep_avail=$(kubectl -n ledger get deploy phoenix-api -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true)
if [[ "$ns_inst" != "$INST" || "$dep_inst" != "$INST" ]]; then
  say_fail "ledger/phoenix-api was recreated or altered"
fi
if [[ "${dep_avail:-0}" -lt 1 ]]; then
  say_fail "ledger/phoenix-api has no available replicas after upgrade"
fi

if [[ "$FAIL" -eq 0 ]]; then
  echo "OK: kubeadm control plane, kubelet, kubectl, and node upgraded cleanly to ${server_ver} with ledger/phoenix-api available"
fi
exit "$FAIL"

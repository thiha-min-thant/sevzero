#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export KUBECONFIG=/etc/kubernetes/admin.conf

# 1. Switch Kubernetes apt repo and keyring from v1.34 to v1.35.
curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.35/deb/Release.key \
  | gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo 'deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.35/deb/ /' \
  > /etc/apt/sources.list.d/kubernetes.list

# 2. Upgrade kubeadm first.
apt-mark unhold kubeadm >/dev/null
apt-get update -qq >/dev/null
apt-get install -y -qq --no-install-recommends kubeadm >/dev/null
apt-mark hold kubeadm >/dev/null

# 3. Apply kubeadm control-plane upgrade.
target_ver=$(kubeadm version -o short)
kubeadm upgrade apply "$target_ver" -y >/dev/null

# 4. Drain node, upgrade kubelet and kubectl, restart kubelet, uncordon.
node_name=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
kubectl drain "$node_name" --ignore-daemonsets --delete-emptydir-data >/dev/null

apt-mark unhold kubelet kubectl >/dev/null
apt-get install -y -qq --no-install-recommends kubelet kubectl >/dev/null
apt-mark hold kubelet kubectl >/dev/null

systemctl daemon-reload
systemctl restart kubelet
kubectl uncordon "$node_name" >/dev/null

# 5. Wait for node Ready on v1.35.* and ledger/phoenix-api Available.
for _ in $(seq 1 60); do
  kver=$(kubectl get node "$node_name" -o jsonpath='{.status.nodeInfo.kubeletVersion}' 2>/dev/null || true)
  ready=$(kubectl get node "$node_name" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  if [[ "$kver" == v1.35.* && "$ready" == "True" ]]; then
    break
  fi
  sleep 2
done

kubectl -n ledger rollout status deploy/phoenix-api --timeout=120s >/dev/null

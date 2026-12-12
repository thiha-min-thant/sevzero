#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

instance_of() {
  printf '%s:k8s/upgrades/kubeadm-control-plane-upgrade' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

# 1. Kernel modules and sysctl required by kubeadm.
modprobe overlay || true
modprobe br_netfilter || true
cat > /etc/sysctl.d/99-kubernetes-cri.conf <<'EOF'
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sysctl --system >/dev/null 2>&1 || true
swapoff -a || true

# 2. Install containerd and Kubernetes v1.34 packages from pkgs.k8s.io.
apt-get update -qq >/dev/null
apt-get install -y -qq --no-install-recommends \
  apt-transport-https ca-certificates curl gpg containerd >/dev/null

mkdir -p /etc/containerd
containerd config default > /etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
sed -i 's|bin_dir = "/usr/lib/cni"|bin_dir = "/opt/cni/bin"|' /etc/containerd/config.toml
sed -i 's|sandbox_image = "registry.k8s.io/pause:[^"]*"|sandbox_image = "registry.k8s.io/pause:3.10.1"|' /etc/containerd/config.toml
systemctl enable --now containerd >/dev/null 2>&1
systemctl restart containerd

mkdir -p /etc/apt/keyrings
chmod 0755 /etc/apt/keyrings
curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.34/deb/Release.key \
  | gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo 'deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.34/deb/ /' \
  > /etc/apt/sources.list.d/kubernetes.list

apt-get update -qq >/dev/null
apt-get install -y -qq --no-install-recommends kubelet kubeadm kubectl >/dev/null
apt-mark hold kubelet kubeadm kubectl >/dev/null

# 3. Configure a local bridge CNI using kubernetes-cni plugins so single-node pods come up immediately.
mkdir -p /etc/cni/net.d
cat > /etc/cni/net.d/10-sev-bridge.conflist <<'EOF'
{
  "cniVersion": "1.0.0",
  "name": "sev-bridge",
  "plugins": [
    {
      "type": "bridge",
      "bridge": "cni0",
      "isGateway": true,
      "ipMasq": true,
      "ipam": {
        "type": "host-local",
        "subnet": "10.244.0.0/24",
        "routes": [{ "dst": "0.0.0.0/0" }]
      }
    },
    {
      "type": "portmap",
      "capabilities": { "portMappings": true }
    }
  ]
}
EOF

# 4. Initialize single-node kubeadm v1.34 control plane.
k8s_ver=$(kubeadm version -o short)
kubeadm init --kubernetes-version="$k8s_ver" --pod-network-cidr=10.244.0.0/16 --ignore-preflight-errors=NumCPU,Mem >/dev/null

mkdir -p /root/.kube
cp /etc/kubernetes/admin.conf /root/.kube/config
chmod 0600 /root/.kube/config
export KUBECONFIG=/etc/kubernetes/admin.conf

# Allow workloads on the single control-plane node.
kubectl taint nodes --all node-role.kubernetes.io/control-plane- >/dev/null 2>&1 || true

for _ in $(seq 1 60); do
  if kubectl get nodes --no-headers 2>/dev/null | grep -E ' Ready ' >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

# 5. Deploy collateral workload ledger/phoenix-api.
kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ledger
  annotations:
    ledger.internal/instance: "${INST}"
EOF

for _ in $(seq 1 30); do
  if kubectl -n ledger get serviceaccount default >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

kubectl apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: phoenix-api
  namespace: ledger
  annotations:
    ledger.internal/instance: "${INST}"
spec:
  replicas: 1
  selector:
    matchLabels:
      app: phoenix-api
  template:
    metadata:
      labels:
        app: phoenix-api
    spec:
      containers:
        - name: api
          image: busybox:1.37
          command: ["sh", "-c", "sleep 3600"]
EOF

kubectl -n ledger rollout status deploy/phoenix-api --timeout=120s >/dev/null

#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

instance_of() {
  printf '%s:k8s/security/apparmor-profile' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

# 1. Ensure AppArmor userspace tools and curl are installed.
if ! command -v apparmor_parser >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
  apt-get update -qq >/dev/null
  apt-get install -y -qq --no-install-recommends apparmor apparmor-utils curl ca-certificates >/dev/null
fi

if [[ "$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null || true)" != "Y" ]]; then
  echo "AppArmor LSM is not enabled in this VM kernel" >&2
  exit 1
fi

# 2. Install single-node k3s (pinned version) so kubelet + containerd run with host AppArmor LSM.
if ! command -v k3s >/dev/null 2>&1; then
  curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION="v1.34.3+k3s1" \
    INSTALL_K3S_EXEC="server --disable=traefik,servicelb,metrics-server --write-kubeconfig-mode=644" \
    sh - >/dev/null 2>&1
fi

mkdir -p /root/.kube
cp /etc/rancher/k3s/k3s.yaml /root/.kube/config
chmod 0600 /root/.kube/config
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml

for _ in $(seq 1 60); do
  if kubectl get nodes --no-headers 2>/dev/null | grep -E ' Ready ' >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

# 3. Stage the AppArmor profile on disk without loading it into the kernel.
mkdir -p /etc/apparmor.d
cat > /etc/apparmor.d/ledger-deny-write <<'EOF'
#include <tunables/global>

profile ledger-deny-write flags=(attach_disconnected,mediate_deleted) {
  #include <abstractions/base>

  file,
  deny /tmp/** w,
  deny /var/tmp/** w,
}
EOF
chmod 0644 /etc/apparmor.d/ledger-deny-write
# Ensure profile is unloaded at start.
apparmor_parser -R /etc/apparmor.d/ledger-deny-write >/dev/null 2>&1 || true

# 4. Deploy namespace ledger first and wait for its default ServiceAccount.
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
apiVersion: v1
kind: Pod
metadata:
  name: phoenix-writer
  namespace: ledger
  labels:
    app: phoenix-writer
spec:
  containers:
    - name: writer
      image: busybox:1.37
      command: ["sh", "-c", "sleep 3600"]
---
apiVersion: v1
kind: Pod
metadata:
  name: phoenix-control
  namespace: ledger
  labels:
    app: phoenix-control
  annotations:
    ledger.internal/instance: "${INST}"
spec:
  containers:
    - name: control
      image: busybox:1.37
      command: ["sh", "-c", "sleep 3600"]
EOF

kubectl -n ledger wait --for=condition=Ready pod/phoenix-writer pod/phoenix-control --timeout=120s >/dev/null

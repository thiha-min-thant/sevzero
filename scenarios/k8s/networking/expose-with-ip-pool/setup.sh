#!/usr/bin/env bash
# Prepares the starting state for k8s/networking/expose-with-ip-pool: a
# three-node cluster on Cilium with LB-IPAM and L2 Announcements enabled,
# phoenix-api behind an internal ClusterIP Service, an unlabelled pending
# LoadBalancer Service phoenix-internal, and a LAN client probe on the control
# plane. Nothing is broken; the trainee creates the LoadBalancer Service, IP
# pool and L2 announcement policy. Host script: bash 3.2, kubectl only.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
DEADLINE=$(( $(date +%s) + 270 ))
budget() {
  local want=$1 left
  left=$(( DEADLINE - $(date +%s) ))
  if [ "$left" -lt 1 ]; then left=1; fi
  if [ "$left" -lt "$want" ]; then echo "$left"; else echo "$want"; fi
}
k() { kubectl --request-timeout=60s "$@"; }
mark() { echo "setup: +$SECONDS""s $*"; }
die() {
  echo "setup: $*" >&2
  kubectl --request-timeout=10s -n "$NS" get all >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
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

ADDON="$SEV_SCENARIO_DIR/../../_addons/cilium"
[ -f "$ADDON/install.sh" ] || die "the Cilium add-on is not at $ADDON; this scenario needs scenarios/k8s/_addons beside its topic directory"
# shellcheck source=/dev/null
. "$ADDON/install.sh"

# Install Cilium CNI from the shared add-on (waits for all three nodes Ready).
install_cilium "$ADDON"

# Grant cilium-agent lease RBAC in kube-system and enable kube-proxy
# replacement plus L2 Announcements without modifying the shared add-on.
k apply -f manifests/05-cilium-l2-rbac.yaml >/dev/null || cilium_die "could not apply Cilium L2 lease RBAC"
k -n kube-system patch configmap cilium-config --type=merge -p '{
  "data": {
    "kube-proxy-replacement": "true",
    "enable-l2-announcements": "true",
    "l2-announcements-lease-duration": "3s",
    "l2-announcements-renew-deadline": "1s",
    "l2-announcements-retry-period": "200ms",
    "devices": "eth0"
  }
}' >/dev/null || cilium_die "could not patch cilium-config for L2 Announcements"
k -n kube-system rollout restart ds/cilium >/dev/null \
  || cilium_die "could not restart Cilium after enabling L2 Announcements"
kubectl -n kube-system rollout status ds/cilium --timeout="$(budget 180)s" >/dev/null \
  || cilium_die "cilium-agent did not roll out after enabling L2 Announcements"
kubectl wait --for=condition=Established --timeout="$(budget 60)s" \
  crd/ciliumloadbalancerippools.cilium.io crd/ciliuml2announcementpolicies.cilium.io >/dev/null \
  || cilium_die "the Cilium LB-IPAM or L2 Announcement CRDs were not registered"
mark "Cilium LB-IPAM and L2 Announcements enabled"

# Label the two workers as edge nodes; keep the control plane unlabelled.
CP_NODE=$(k get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[0].metadata.name}') \
  || die "could not find the control-plane node"
WORKERS=$(k get nodes -l '!node-role.kubernetes.io/control-plane' --sort-by=.metadata.name -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}') \
  || die "could not list the worker nodes"
[ "$(printf '%s\n' "$WORKERS" | grep -c .)" = "2" ] || die "expected two worker nodes, found: $WORKERS"
EDGE1=$(printf '%s\n' "$WORKERS" | sed -n '1p')
EDGE2=$(printf '%s\n' "$WORKERS" | sed -n '2p')
k label node "$EDGE1" "$EDGE2" role=edge --overwrite >/dev/null || die "could not label edge workers"

# Add an on-link route on the control plane for 198.51.100.240/28 so it acts
# as a peer on the eth0 L2 segment, then delete the setup pod.
k -n kube-system apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: sev-l2route-cp
  namespace: kube-system
spec:
  restartPolicy: Never
  nodeName: $CP_NODE
  hostNetwork: true
  tolerations:
    - operator: Exists
  containers:
    - name: netcfg
      image: registry.k8s.io/e2e-test-images/agnhost:2.57
      command: ["sh", "-c", "ip route replace 198.51.100.240/28 dev eth0 scope link"]
      securityContext:
        capabilities:
          add: ["NET_ADMIN"]
EOF
kubectl -n kube-system wait --for=jsonpath='{.status.phase}'=Succeeded pod/sev-l2route-cp --timeout="$(budget 90)s" >/dev/null \
  || die "control-plane route setup pod did not succeed: $(k -n kube-system logs sev-l2route-cp 2>&1 || true)"
k -n kube-system delete pod sev-l2route-cp --ignore-not-found --wait=false >/dev/null 2>&1 || true
mark "on-link route 198.51.100.240/28 configured on $CP_NODE"

# Deploy workloads and Services.
k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace"
k apply -f manifests/10-phoenix-api.yaml -f manifests/15-phoenix-internal.yaml -f manifests/20-wren-probe.yaml >/dev/null \
  || die "could not apply workloads"

# Record salted node hashes on the namespace and nonces on untouched objects.
k annotate namespace "$NS" \
  "ledger.internal/instance=$SEV_NONCE" \
  "ledger.internal/cp-node=$(sha256_of "$SEV_NONCE:$CP_NODE")" \
  "ledger.internal/edge-1=$(sha256_of "$SEV_NONCE:$EDGE1")" \
  "ledger.internal/edge-2=$(sha256_of "$SEV_NONCE:$EDGE2")" \
  --overwrite >/dev/null || die "could not tag namespace $NS"
k -n "$NS" annotate deploy phoenix-api wren-probe "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Deployments"
k -n "$NS" annotate svc phoenix-api phoenix-internal "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Services"

kubectl -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget 120)s" >/dev/null || die "phoenix-api did not roll out"
kubectl -n "$NS" rollout status deploy/wren-probe --timeout="$(budget 120)s" >/dev/null || die "wren-probe did not roll out"

# Confirm starting state: internal ClusterIP answers, phoenix-internal has no IP.
# Retry briefly while Cilium finishes syncing the new EndpointSlice into its eBPF map.
api_ip=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.clusterIP}')
reply=""
for _ in $(seq 1 15); do
  reply=$(k -n "$NS" exec deploy/wren-probe -- curl -sS --max-time 5 "http://$api_ip:8080/hostname" 2>&1 || true)
  case "$reply" in
    phoenix-api-*) break ;;
  esac
  sleep 1
done
case "$reply" in
  phoenix-api-*) ;;
  *) cilium_die "wren-probe cannot reach internal Service phoenix-api ($api_ip:8080): ${reply:-no reply}" ;;
esac
int_vip=$(k -n "$NS" get svc phoenix-internal -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
[ -z "$int_vip" ] || die "phoenix-internal unexpectedly received an external IP at setup: $int_vip"
mark "phoenix-api ready (2 replicas); phoenix-internal pending; edge nodes $EDGE1 and $EDGE2"

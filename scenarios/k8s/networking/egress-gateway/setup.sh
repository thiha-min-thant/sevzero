#!/usr/bin/env bash
# Prepares the starting state for k8s/networking/egress-gateway: a three-node
# cluster on Cilium with Egress Gateway enabled, simulated external partner
# endpoints on the control plane (198.51.100.50 and 198.51.100.60), and three
# callers on the workload worker logging the source IP the endpoints see.
# Nothing is broken; the trainee writes the CiliumEgressGatewayPolicy.
# Runs on the host with kubectl only, written for bash 3.2.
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
  kubectl --request-timeout=10s -n gameday get all >&2 || true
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
# wait_log NS DEPLOY SUFFIX TRIES: true once one of the caller's last two log
# lines ends with " SUFFIX", checked every 3 s and never past the deadline.
wait_log() {
  local ns=$1 deploy=$2 suffix=$3 tries=$4 i=0 lines line
  while [ "$i" -lt "$tries" ]; do
    if [ "$(date +%s)" -ge "$DEADLINE" ]; then return 1; fi
    lines=$(k -n "$ns" logs "deploy/$deploy" --tail=2 2>/dev/null || true)
    while IFS= read -r line; do
      case "$line" in
        *" $suffix") return 0 ;;
      esac
    done <<EOT
$lines
EOT
    sleep 3
    i=$(( i + 1 ))
  done
  return 1
}

ADDON="$SEV_SCENARIO_DIR/../../_addons/cilium"
[ -f "$ADDON/install.sh" ] || die "the Cilium add-on is not at $ADDON; this scenario needs scenarios/k8s/_addons beside its topic directory"
# shellcheck source=/dev/null
. "$ADDON/install.sh"

# Install Cilium CNI from the shared add-on (waits for all three nodes Ready).
install_cilium "$ADDON"

# Enable kube-proxy replacement, BPF masquerading and Egress Gateway in Cilium
# without editing the shared add-on manifests.
k -n kube-system patch configmap cilium-config --type=merge -p '{
  "data": {
    "kube-proxy-replacement": "true",
    "enable-bpf-masquerade": "true",
    "enable-egress-gateway": "true",
    "devices": "eth0"
  }
}' >/dev/null || cilium_die "could not patch cilium-config for Egress Gateway"
k -n kube-system rollout restart deploy/cilium-operator ds/cilium >/dev/null \
  || cilium_die "could not restart Cilium after enabling Egress Gateway"
kubectl -n kube-system rollout status deploy/cilium-operator --timeout="$(budget 120)s" >/dev/null \
  || cilium_die "cilium-operator did not roll out after enabling Egress Gateway"
kubectl -n kube-system rollout status ds/cilium --timeout="$(budget 180)s" >/dev/null \
  || cilium_die "cilium-agent did not roll out after enabling Egress Gateway"
kubectl wait --for=condition=Established --timeout="$(budget 60)s" \
  crd/ciliumegressgatewaypolicies.cilium.io >/dev/null \
  || cilium_die "the CiliumEgressGatewayPolicy CRD was not registered"
mark "Cilium Egress Gateway enabled"

# Discover nodes dynamically so no cluster name or Docker CIDR is hardcoded.
CP_NODE=$(k get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[0].metadata.name}') \
  || die "could not find the control-plane node"
CP_IP=$(k get node "$CP_NODE" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}') \
  || die "could not read the control-plane InternalIP"
WORKERS=$(k get nodes -l '!node-role.kubernetes.io/control-plane' --sort-by=.metadata.name -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}') \
  || die "could not list the worker nodes"
[ "$(printf '%s\n' "$WORKERS" | grep -c .)" = "2" ] || die "expected two worker nodes, found: $WORKERS"
WORKER1=$(printf '%s\n' "$WORKERS" | sed -n '1p')
WORKER2=$(printf '%s\n' "$WORKERS" | sed -n '2p')
W1_IP=$(k get node "$WORKER1" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}') \
  || die "could not read $WORKER1 InternalIP"

k label node "$WORKER1" role=workload --overwrite >/dev/null || die "could not label $WORKER1"
k label node "$WORKER2" role=egress-gateway --overwrite >/dev/null || die "could not label $WORKER2"

# Stage two RFC 5737 external partner IPs on the control plane and route the
# /24 to it from both workers, then remove the one-shot setup pods.
run_netcfg() {
  local pod=$1 node=$2 cmd=$3
  k -n kube-system apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: kube-system
spec:
  restartPolicy: Never
  nodeName: $node
  hostNetwork: true
  tolerations:
    - operator: Exists
  containers:
    - name: netcfg
      image: registry.k8s.io/e2e-test-images/agnhost:2.57
      command: ["sh", "-c", "$cmd"]
      securityContext:
        capabilities:
          add: ["NET_ADMIN"]
EOF
}
run_netcfg sev-netcfg-cp "$CP_NODE" "ip addr replace 198.51.100.50/32 dev lo && ip addr replace 198.51.100.60/32 dev lo" \
  || die "could not create control-plane netcfg pod"
run_netcfg sev-netcfg-w1 "$WORKER1" "ip route replace 198.51.100.0/24 via $CP_IP dev eth0" \
  || die "could not create worker1 netcfg pod"
run_netcfg sev-netcfg-w2 "$WORKER2" "ip route replace 198.51.100.0/24 via $CP_IP dev eth0" \
  || die "could not create worker2 netcfg pod"
for p in sev-netcfg-cp sev-netcfg-w1 sev-netcfg-w2; do
  kubectl -n kube-system wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$p" --timeout="$(budget 90)s" >/dev/null \
    || die "node network setup pod $p did not succeed: $(k -n kube-system logs "$p" 2>&1 || true)"
  k -n kube-system delete pod "$p" --ignore-not-found --wait=false >/dev/null 2>&1 || true
done
mark "external partner routes configured (198.51.100.50, 198.51.100.60 via $CP_NODE)"

# Deploy the external sink and the three callers.
k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create namespaces"
k apply -f manifests/10-wren-sink.yaml -f manifests/20-phoenix-reporter.yaml \
  -f manifests/21-phoenix-web.yaml -f manifests/22-gameday-reporter.yaml >/dev/null \
  || die "could not apply workloads"

# Record the nonce on the Deployments (their only update, so generation is 2)
# and salted hashes of both worker node names on namespace ledger so moving
# node labels cannot fool check.sh.
k annotate namespace "$NS" \
  "ledger.internal/instance=$SEV_NONCE" \
  "ledger.internal/workload-node=$(sha256_of "$SEV_NONCE:$WORKER1")" \
  "ledger.internal/gateway-node=$(sha256_of "$SEV_NONCE:$WORKER2")" \
  --overwrite >/dev/null || die "could not tag namespace $NS"
k -n "$NS" annotate deploy phoenix-reporter phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Deployments in $NS"
k -n gameday annotate deploy wren-sink phoenix-reporter "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Deployments in gameday"

kubectl -n gameday rollout status deploy/wren-sink --timeout="$(budget 120)s" >/dev/null || die "wren-sink did not roll out"
kubectl -n "$NS" rollout status deploy/phoenix-reporter --timeout="$(budget 120)s" >/dev/null || die "ledger/phoenix-reporter did not roll out"
kubectl -n "$NS" rollout status deploy/phoenix-web --timeout="$(budget 120)s" >/dev/null || die "ledger/phoenix-web did not roll out"
kubectl -n gameday rollout status deploy/phoenix-reporter --timeout="$(budget 120)s" >/dev/null || die "gameday/phoenix-reporter did not roll out"

# Confirm the starting state: every caller leaves from worker1's IP.
wait_log "$NS" phoenix-reporter "partner=$W1_IP other=$W1_IP" 25 \
  || cilium_die "ledger/phoenix-reporter is not reaching the partner endpoints from $W1_IP"
wait_log "$NS" phoenix-web "partner=$W1_IP" 25 \
  || cilium_die "ledger/phoenix-web is not reaching 198.51.100.50 from $W1_IP"
wait_log gameday phoenix-reporter "partner=$W1_IP" 25 \
  || cilium_die "gameday/phoenix-reporter is not reaching 198.51.100.50 from $W1_IP"
mark "all three callers currently exit from $WORKER1 ($W1_IP); gateway node is $WORKER2"

#!/usr/bin/env bash
# Builds the broken environment for k8s/networking/fix-node-route-drop:
# deploys phoenix-api and phoenix-archive on the worker node and phoenix-web
# on the control-plane node in namespace ledger, confirms both Services are
# reachable, then injects a standing platform blackhole route (198.51.100.0/24)
# and a stray /32 blackhole route targeting phoenix-api's pod IP on the
# control-plane node. Runs on the host with kubectl only, written for bash 3.2.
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
  kubectl --request-timeout=10s -n "$NS" get all -o wide >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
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

kubectl wait --for=condition=Ready nodes --all --timeout="$(budget 90)s" >/dev/null \
  || die "nodes did not become Ready"
kubectl -n kube-system rollout status ds/kube-proxy --timeout="$(budget 90)s" >/dev/null \
  || die "kube-proxy DaemonSet did not become Ready"

CP_NODE=$(k get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[0].metadata.name}') \
  || die "could not find control-plane node"
[ -n "$CP_NODE" ] || die "control-plane node name is empty"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/10-phoenix-api.yaml >/dev/null || die "could not apply phoenix-api"
k apply -f manifests/15-phoenix-archive.yaml >/dev/null || die "could not apply phoenix-archive"
k apply -f manifests/20-phoenix-web.yaml >/dev/null || die "could not apply phoenix-web"

for d in phoenix-api phoenix-archive phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null \
    || die "Deployment $d did not roll out"
done

# Confirm healthy cross-node baseline before injecting the blackhole route.
healthy=0
for _ in $(seq 1 25); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if k -n "$NS" logs deploy/phoenix-web --tail=2 2>/dev/null | grep -E 'api=ok\(phoenix-api-[a-z0-9-]+\) archive=ok\(phoenix-archive-[a-z0-9-]+\)$' >/dev/null; then
    healthy=1
    break
  fi
  sleep 2
done
[ "$healthy" -eq 1 ] || die "phoenix-web did not reach both phoenix-api and phoenix-archive before fault injection"

api_line=$(k -n "$NS" get pods -l app=phoenix-api --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.uid}{"|"}{.items[0].status.podIP}{"|"}{.items[0].spec.nodeName}') \
  || die "could not read phoenix-api pod"
IFS='|' read -r api_uid api_pod_ip api_node <<EOT
$api_line
EOT
[ -n "$api_uid" ] && [ -n "$api_pod_ip" ] && [ -n "$api_node" ] || die "missing phoenix-api pod identity"
[ "$api_node" != "$CP_NODE" ] || die "expected phoenix-api on worker node, got $api_node"

worker_cidr=$(k get node "$api_node" -o jsonpath='{.spec.podCIDR}') || die "could not read worker podCIDR"
[ -n "$worker_cidr" ] || die "worker podCIDR is empty"

api_deploy_uid=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.uid}') || die "could not read phoenix-api deploy uid"
api_svc_uid=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.uid}') || die "could not read phoenix-api svc uid"
arc_deploy_uid=$(k -n "$NS" get deploy phoenix-archive -o jsonpath='{.metadata.uid}') || die "could not read phoenix-archive deploy uid"
arc_svc_uid=$(k -n "$NS" get svc phoenix-archive -o jsonpath='{.metadata.uid}') || die "could not read phoenix-archive svc uid"
web_deploy_uid=$(k -n "$NS" get deploy phoenix-web -o jsonpath='{.metadata.uid}') || die "could not read phoenix-web deploy uid"
api_svc_ip=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.clusterIP}') || die "could not read phoenix-api ClusterIP"

k annotate namespace "$NS" \
  "ledger.internal/api-deploy-uid-hash=$(hash_uid "$api_deploy_uid")" \
  "ledger.internal/api-svc-uid-hash=$(hash_uid "$api_svc_uid")" \
  "ledger.internal/archive-deploy-uid-hash=$(hash_uid "$arc_deploy_uid")" \
  "ledger.internal/archive-svc-uid-hash=$(hash_uid "$arc_svc_uid")" \
  "ledger.internal/web-deploy-uid-hash=$(hash_uid "$web_deploy_uid")" \
  "ledger.internal/api-pod-hash=$(hash_uid "$api_uid:$api_pod_ip:$api_svc_ip")" \
  "ledger.internal/worker-cidr=$worker_cidr" \
  --overwrite >/dev/null \
  || die "could not annotate namespace $NS with baseline hashes"

# Deploy a read-only hostNetwork observer pod on control-plane so check.sh can
# inspect the node routing table without creating pods, and inject the standing
# platform blackhole route plus the stray /32 blackhole route for phoenix-api.
cat <<EOF | k apply -f - >/dev/null || die "could not create wren-node-agent pod"
apiVersion: v1
kind: Pod
metadata:
  name: wren-node-agent
  namespace: kube-system
  labels:
    app: wren-node-agent
spec:
  nodeName: $CP_NODE
  hostNetwork: true
  tolerations:
    - operator: Exists
  containers:
    - name: agent
      image: registry.k8s.io/e2e-test-images/agnhost:2.57
      args: ["pause"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
EOF
kubectl -n kube-system wait --for=condition=Ready pod/wren-node-agent --timeout="$(budget 60)s" >/dev/null \
  || die "wren-node-agent pod did not become Ready"

helper=wren-route-setup
k -n kube-system delete pod "$helper" --ignore-not-found --wait=true >/dev/null 2>&1 || true
cat <<EOF | k apply -f - >/dev/null || die "could not create $helper pod"
apiVersion: v1
kind: Pod
metadata:
  name: $helper
  namespace: kube-system
spec:
  nodeName: $CP_NODE
  hostNetwork: true
  restartPolicy: Never
  tolerations:
    - operator: Exists
  containers:
    - name: net
      image: registry.k8s.io/e2e-test-images/agnhost:2.57
      imagePullPolicy: IfNotPresent
      securityContext:
        runAsUser: 0
        capabilities:
          add: ["NET_ADMIN"]
      command: ["/bin/sh", "-c"]
      args:
        - |
          set -e
          ip route replace blackhole 198.51.100.0/24
          ip route replace blackhole ${api_pod_ip}/32
EOF

phase=""
for _ in $(seq 1 30); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  phase=$(k -n kube-system get pod "$helper" -o jsonpath='{.status.phase}' 2>/dev/null) || true
  case "$phase" in Succeeded|Failed) break ;; esac
  sleep 2
done
helper_logs=$(k -n kube-system logs "$helper" 2>/dev/null || true)
k -n kube-system delete pod "$helper" --wait=true >/dev/null 2>&1 || true
[ "$phase" = "Succeeded" ] || die "$helper failed (phase=${phase:-unknown}): $helper_logs"

# Wait for the symptom: phoenix-api drops while phoenix-archive stays reachable.
broken=0
for _ in $(seq 1 25); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if k -n "$NS" logs deploy/phoenix-web --tail=2 2>/dev/null | grep -E 'api=unreachable archive=ok\(phoenix-archive-[a-z0-9-]+\)$' >/dev/null; then
    broken=1
    break
  fi
  sleep 2
done
[ "$broken" -eq 1 ] || die "phoenix-web did not log api=unreachable archive=ok after route injection"
mark "stray blackhole route for $api_pod_ip/32 on $CP_NODE; phoenix-web logs api=unreachable archive=ok"

#!/usr/bin/env bash
# Builds the broken environment for k8s/networking/packet-path-debug: deploys
# phoenix-api, phoenix-archive, and phoenix-web in namespace ledger, confirms
# both Services are reachable, then injects a standing platform egress-guard
# rule (198.51.100.0/24) and a stray maintenance DROP rule targeting
# phoenix-api's pod IP on TCP 8080 in the node's filter FORWARD chain. Runs on
# the host with kubectl only, written for bash 3.2.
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
sha256_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | sha256sum)
  else
    digest=$(printf '%s' "$1" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}

kubectl wait --for=condition=Ready nodes --all --timeout="$(budget 60)s" >/dev/null \
  || die "node did not become Ready"
kubectl -n kube-system rollout status ds/kube-proxy --timeout="$(budget 60)s" >/dev/null \
  || die "kube-proxy DaemonSet did not become Ready"

NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}') || die "could not read node name"
[ -n "$NODE" ] || die "cluster has no node"
KP_IMAGE=$(k -n kube-system get ds kube-proxy -o jsonpath='{.spec.template.spec.containers[0].image}') || die "could not read kube-proxy image"
[ -n "$KP_IMAGE" ] || die "kube-proxy image is empty"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/10-phoenix-api.yaml >/dev/null || die "could not apply phoenix-api"
k apply -f manifests/15-phoenix-archive.yaml >/dev/null || die "could not apply phoenix-archive"
k apply -f manifests/20-phoenix-web.yaml >/dev/null || die "could not apply phoenix-web"

k -n "$NS" annotate deploy phoenix-api phoenix-archive phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Deployments"
k -n "$NS" annotate svc phoenix-api phoenix-archive "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Services"

for d in phoenix-api phoenix-archive phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null \
    || die "Deployment $d did not roll out"
done

# Confirm healthy baseline before injecting the packet-path fault.
healthy=0
for _ in $(seq 1 25); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if k -n "$NS" logs deploy/phoenix-web --tail=2 2>/dev/null | grep 'api=ok archive=ok' >/dev/null; then
    healthy=1
    break
  fi
  sleep 2
done
[ "$healthy" -eq 1 ] || die "phoenix-web did not reach both phoenix-api and phoenix-archive before fault injection"

api_line=$(k -n "$NS" get pods -l app=phoenix-api --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.uid}{"|"}{.items[0].status.podIP}') || die "could not read phoenix-api pod"
IFS='|' read -r api_uid api_pod_ip <<EOT
$api_line
EOT
api_svc_ip=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.clusterIP}') || die "could not read phoenix-api ClusterIP"
[ -n "$api_uid" ] && [ -n "$api_pod_ip" ] && [ -n "$api_svc_ip" ] || die "missing phoenix-api identity (uid=$api_uid podIP=$api_pod_ip svcIP=$api_svc_ip)"

k annotate namespace "$NS" "ledger.internal/instance=$SEV_NONCE" \
  "ledger.internal/api-pod=$(sha256_of "$SEV_NONCE:$api_uid:$api_pod_ip:$api_svc_ip")" --overwrite >/dev/null \
  || die "could not tag namespace $NS"

# Inject the standing platform egress-guard rule and the stray maintenance DROP
# rule via a short-lived NET_ADMIN hostNetwork pod using kube-proxy's preloaded
# image, then delete the helper pod.
helper=wren-net-setup
k -n kube-system delete pod "$helper" --ignore-not-found --wait=true >/dev/null 2>&1 || true
cat <<EOF | k apply -f - >/dev/null || die "could not create $helper pod"
apiVersion: v1
kind: Pod
metadata:
  name: $helper
  namespace: kube-system
spec:
  nodeName: $NODE
  hostNetwork: true
  restartPolicy: Never
  tolerations:
    - operator: Exists
  containers:
    - name: net
      image: $KP_IMAGE
      imagePullPolicy: IfNotPresent
      securityContext:
        runAsUser: 0
        capabilities:
          add: ["NET_ADMIN"]
      command: ["/bin/sh", "-c"]
      args:
        - |
          set -e
          iptables -t filter -I FORWARD 1 -d 198.51.100.0/24 -m comment --comment wren-egress-guard -j DROP
          iptables -t filter -I FORWARD 1 -d ${api_pod_ip}/32 -p tcp --dport 8080 -m comment --comment wren-maint-drop -j DROP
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
  if k -n "$NS" logs deploy/phoenix-web --tail=2 2>/dev/null | grep 'api=unreachable archive=ok' >/dev/null; then
    broken=1
    break
  fi
  sleep 2
done
[ "$broken" -eq 1 ] || die "phoenix-web did not log api=unreachable archive=ok after fault injection"
mark "stray FORWARD DROP rule blocking phoenix-api ($api_pod_ip:8080); phoenix-web logs api=unreachable archive=ok"

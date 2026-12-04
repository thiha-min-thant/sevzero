#!/usr/bin/env bash
# Prepares the starting state for k8s/security/sandboxed-runtime-class: a
# three-node cluster where -worker2 carries the containerd runtime handler
# wren-sandbox, label runtime=sandboxed, and taint runtime=sandboxed:NoSchedule.
# phoenix-api and phoenix-untrusted initially run on the general worker with
# the default runtime. Nothing is broken; the trainee creates RuntimeClass
# wren-sandbox and updates phoenix-untrusted in place to use it. Runs on the
# host with kubectl only, written for bash 3.2.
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
  kubectl --request-timeout=10s get nodes -o wide >&2 || true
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

# kind waits for the control plane only; wait for both workers to join and be Ready.
kubectl wait --for=condition=Ready nodes --all --timeout="$(budget 180)s" >/dev/null \
  || die "not every node became Ready: $(k get nodes 2>&1 || true)"

WORKERS=$(k get nodes -l '!node-role.kubernetes.io/control-plane' --sort-by=.metadata.name -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}') \
  || die "could not list worker nodes"
[ "$(printf '%s\n' "$WORKERS" | grep -c .)" = "2" ] || die "expected two worker nodes, found: $WORKERS"
WORKER1=$(printf '%s\n' "$WORKERS" | sed -n '1p')
WORKER2=$(printf '%s\n' "$WORKERS" | sed -n '2p')
case "$WORKER2" in
  *-worker2) ;;
  *) die "expected second worker name to end in -worker2, got: $WORKER2 (first: $WORKER1)" ;;
esac

# Configure the dedicated containerd runtime handler wren-sandbox on -worker2
# only, using a short-lived privileged pod pinned directly to -worker2.
SETUP_POD=wren-runtime-setup
k -n kube-system delete pod "$SETUP_POD" --ignore-not-found --wait=true >/dev/null 2>&1 || true
sed -e "s/__WORKER2__/$WORKER2/g" -e "s/__SETUP_POD__/$SETUP_POD/g" <<'EOF' | k apply -f - >/dev/null || die "could not create $SETUP_POD on $WORKER2"
apiVersion: v1
kind: Pod
metadata:
  name: __SETUP_POD__
  namespace: kube-system
spec:
  nodeName: __WORKER2__
  hostPID: true
  restartPolicy: Never
  tolerations:
    - operator: Exists
  containers:
    - name: setup
      image: registry.k8s.io/e2e-test-images/agnhost:2.57
      securityContext:
        privileged: true
      command:
        - /bin/sh
        - -c
        - |
          set -eu
          cfg=/host/etc/containerd/config.toml
          if ! grep 'runtimes\.wren-sandbox' "$cfg" >/dev/null 2>&1; then
            cp -p "$cfg" "$cfg.tmp"
            printf '\n[plugins."io.containerd.grpc.v1.cri".containerd.runtimes.wren-sandbox]\n  runtime_type = "io.containerd.runc.v2"\n  base_runtime_spec = "/etc/containerd/cri-base.json"\n  [plugins."io.containerd.grpc.v1.cri".containerd.runtimes.wren-sandbox.options]\n    SystemdCgroup = true\n' >> "$cfg.tmp"
            mv "$cfg.tmp" "$cfg"
          fi
          chroot /host systemctl restart containerd
          chroot /host systemctl is-active containerd
      volumeMounts:
        - name: host-root
          mountPath: /host
  volumes:
    - name: host-root
      hostPath:
        path: /
EOF

phase=""
for _ in $(seq 1 60); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  phase=$(k -n kube-system get pod "$SETUP_POD" -o jsonpath='{.status.phase}' 2>/dev/null || true)
  case "$phase" in Succeeded|Failed) break ;; esac
  sleep 2
done
setup_log=$(k -n kube-system logs "$SETUP_POD" 2>&1 || true)
k -n kube-system delete pod "$SETUP_POD" --wait=true >/dev/null 2>&1 || true
[ "$phase" = "Succeeded" ] || die "configuring wren-sandbox handler on $WORKER2 failed (phase=${phase:-none}): $setup_log"

kubectl wait --for=condition=Ready nodes --all --timeout="$(budget 90)s" >/dev/null \
  || die "nodes did not stay Ready after restarting containerd on $WORKER2"
mark "containerd handler wren-sandbox configured on $WORKER2"

# Reserve -worker2 for sandboxed workloads.
k label node "$WORKER2" runtime=sandboxed --overwrite >/dev/null || die "could not label $WORKER2"
k taint node "$WORKER2" runtime=sandboxed:NoSchedule --overwrite >/dev/null || die "could not taint $WORKER2"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/10-phoenix-api.yaml -f manifests/20-phoenix-untrusted.yaml >/dev/null \
  || die "could not apply workloads"

# Tag Deployments once and record a non-forgeable hash of -worker2 on namespace
# ledger so moving the label/taint to another node cannot fool check.sh.
k -n "$NS" annotate deploy phoenix-api phoenix-untrusted "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Deployments"
k annotate namespace "$NS" \
  "ledger.internal/instance=$SEV_NONCE" \
  "ledger.internal/sandbox-node=$(sha256_of "$SEV_NONCE:$WORKER2")" \
  --overwrite >/dev/null || die "could not record sandbox node hash on namespace $NS"

for d in phoenix-api phoenix-untrusted; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done

# Confirm phoenix-untrusted starts on the general worker without a RuntimeClass.
start_node=$(k -n "$NS" get pods -l app=phoenix-untrusted -o jsonpath='{.items[0].spec.nodeName}') \
  || die "could not read phoenix-untrusted pod node"
[ "$start_node" = "$WORKER1" ] || die "expected phoenix-untrusted to start on $WORKER1, got ${start_node:-none}"

found=0
for _ in $(seq 1 20); do
  if k -n "$NS" logs deploy/phoenix-untrusted --tail=1 2>/dev/null | grep "phoenix-untrusted: running on $WORKER1" >/dev/null; then
    found=1
    break
  fi
  sleep 2
done
[ "$found" -eq 1 ] || die "phoenix-untrusted did not log startup on $WORKER1"
mark "workloads ready on $WORKER1; $WORKER2 is tainted and ready for RuntimeClass wren-sandbox"

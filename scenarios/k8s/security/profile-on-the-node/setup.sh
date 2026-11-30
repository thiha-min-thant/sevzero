#!/usr/bin/env bash
# Prepares the starting state for k8s/security/profile-on-the-node: a seccomp
# profile in the kubelet's seccomp directory on the node, and a workload
# that runs Unconfined. The trainee puts the workload under the profile.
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
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}

NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}') || die "could not read the node's name"
[ -n "$NODE" ] || die "the cluster has no node"

# on_node SCRIPT: runs a shell script as root in a pod on the node, with the
# node's /var/lib at /host/var/lib. The scripts have kubectl only, so this
# is how they reach the node's disk. The pod names its node itself and
# tolerates everything; it is gone again when this returns.
on_node() {
  local name=wren-node-seed phase="" i=0
  k -n kube-system delete pod "$name" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  {
    cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $name
  namespace: kube-system
spec:
  nodeName: $NODE
  restartPolicy: Never
  tolerations:
    - operator: Exists
  containers:
    - name: seed
      image: quay.io/curl/curl:8.22.0
      securityContext:
        runAsUser: 0
      command: ["sh", "-c"]
      args:
        - |
EOF
    printf '%s\n' "$1" | sed 's/^/          /'
    cat <<EOF
      volumeMounts:
        - name: var-lib
          mountPath: /host/var/lib
  volumes:
    - name: var-lib
      hostPath:
        path: /var/lib
EOF
  } | k apply -f - >/dev/null || return 1
  while [ "$i" -lt 60 ]; do
    phase=$(k -n kube-system get pod "$name" -o jsonpath='{.status.phase}' 2>/dev/null) || true
    case "$phase" in Succeeded|Failed) break ;; esac
    sleep 2
    i=$(( i + 1 ))
  done
  k -n kube-system logs "$name" 2>/dev/null || true
  k -n kube-system delete pod "$name" --wait=true >/dev/null 2>&1 || true
  [ "$phase" = "Succeeded" ]
}


# The profile, as the security team would ship it: under the kubelet's
# seccomp directory, which is where a Localhost profile is looked up.
profile=$(cat manifests/no-chmod.json) || die "could not read the profile"
seeded=$(on_node "set -eu
d=/host/var/lib/kubelet/seccomp/ledger
mkdir -p \"\$d\"
cat > \"\$d/no-chmod.json\" <<'PROFILE'
$profile
PROFILE
chmod 755 /host/var/lib/kubelet/seccomp \"\$d\"
chmod 644 \"\$d/no-chmod.json\"
ls -l \"\$d\"") || die "could not put the seccomp profile on the node: $seeded"
mark "the profile is on the node as ledger/no-chmod.json"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k apply -f manifests/10-phoenix-importer.yaml >/dev/null || die "could not apply phoenix-importer"
# The Deployment is the trainee's to edit, so only its identity is graded.
k -n "$NS" annotate deploy phoenix-importer "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployment"
kubectl -n "$NS" rollout status deploy/phoenix-importer --timeout="$(budget 150)s" >/dev/null || die "phoenix-importer did not roll out"
found=0
for _ in $(seq 1 20); do
  if k -n "$NS" logs deploy/phoenix-importer --tail=1 2>/dev/null | grep 'phoenix-importer: chmod allowed' >/dev/null; then
    found=1
    break
  fi
  sleep 3
done
[ "$found" -eq 1 ] || die "phoenix-importer is not reporting that chmod is allowed: $(k -n "$NS" logs deploy/phoenix-importer --tail=2 2>&1 || true)"
mark "phoenix-importer runs unconfined and may change file modes"

#!/usr/bin/env bash
# Prepares the starting state for k8s/storage/volume-by-hand: an archive on
# the node's disk and phoenix-archive running without it. Nothing is broken;
# the trainee makes the volume, the claim and the mount. Runs on the host
# with kubectl only, written for bash 3.2.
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

# The archive: an INDEX whose first line check.sh can work out from the
# nonce, and which a pod can only show if it reads this directory.
digest=$(sha256_of "$SEV_NONCE")
INDEX="archive-2025-$(printf '%s' "$digest" | cut -c1-12)"
seeded=$(on_node "set -eu
d=/host/var/lib/ledger/archive
mkdir -p \"\$d/2025\"
printf '%s\n' '$INDEX' > \"\$d/INDEX\"
for q in q1 q2 q3 q4; do printf 'ledger 2025 %s closed\n' \"\$q\" > \"\$d/2025/\$q.ledger\"; done
chmod 755 /host/var/lib/ledger \"\$d\" \"\$d/2025\"
chmod 644 \"\$d/INDEX\" \"\$d\"/2025/*.ledger
ls -l \"\$d\"") || die "could not put the archive on the node: $seeded"
mark "the archive is on the node at /var/lib/ledger/archive"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k apply -f manifests/10-phoenix-archive.yaml >/dev/null || die "could not apply phoenix-archive"
# The Deployment is the trainee's to edit, so only its identity is graded.
k -n "$NS" annotate deploy phoenix-archive "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployment"
kubectl -n "$NS" rollout status deploy/phoenix-archive --timeout="$(budget 150)s" >/dev/null || die "phoenix-archive did not roll out"
found=0
for _ in $(seq 1 20); do
  if k -n "$NS" logs deploy/phoenix-archive --tail=1 2>/dev/null | grep 'archive: no INDEX' >/dev/null; then
    found=1
    break
  fi
  sleep 3
done
[ "$found" -eq 1 ] || die "phoenix-archive is not reporting"
mark "phoenix-archive runs without the archive"

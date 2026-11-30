#!/usr/bin/env bash
# Prepares the starting state for k8s/control-plane/snapshot-of-etcd: a
# ConfigMap written a moment ago, and no snapshot. Nothing is broken; the
# trainee takes the snapshot. Runs on the host with kubectl only, written for
# bash 3.2.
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

SNAPSHOT=/var/lib/etcd/ledger-snapshot.db
NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}') || die "could not read the node's name"
[ -n "$NODE" ] || die "the cluster has no node"
ETCD="etcd-$NODE"
# snapshot_status FILE: what etcd's own tool says of a snapshot file in the
# etcd Pod, as JSON. etcdutl is the tool for it; releases before it was
# split off answer the same question through etcdctl.
snapshot_status() {
  kubectl --request-timeout=30s -n kube-system exec "$ETCD" -- etcdutl snapshot status "$1" -w json 2>/dev/null \
    || kubectl --request-timeout=30s -n kube-system exec "$ETCD" -- etcdctl snapshot status "$1" -w json 2>/dev/null
}

kubectl -n kube-system wait --for=condition=Ready "pod/$ETCD" --timeout="$(budget 120)s" >/dev/null || die "the etcd Pod $ETCD is not ready"
# The task is done with the tools in etcd's own image; make sure they are
# there and that the directory the brief names is the mounted data
# directory.
k -n kube-system exec "$ETCD" -- etcdctl version >/dev/null 2>&1 || die "etcdctl does not run in $ETCD"
mounted=$(k -n kube-system get pod "$ETCD" -o jsonpath='{.spec.containers[0].volumeMounts[?(@.mountPath=="/var/lib/etcd")].name}' 2>/dev/null || true)
[ -n "$mounted" ] || die "$ETCD does not mount /var/lib/etcd"
if snapshot_status "$SNAPSHOT" >/dev/null 2>&1; then
  die "there is already a snapshot at $SNAPSHOT"
fi

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k -n "$NS" create configmap release-marker "--from-literal=release=upgrade-$SEV_NONCE" >/dev/null || die "could not write the ConfigMap release-marker"
k -n "$NS" annotate configmap release-marker "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the ConfigMap"
# What check.sh compares etcd's Pod with afterwards: its UID and how often
# its container has restarted.
state=$(k -n kube-system get pod "$ETCD" -o jsonpath='{.metadata.uid}{"/"}{.status.containerStatuses[0].restartCount}') || die "could not read $ETCD"
k annotate namespace "$NS" "ledger.internal/instance=$SEV_NONCE" "ledger.internal/etcd=$state" --overwrite >/dev/null || die "could not record etcd's state"
mark "release-marker is written; there is no snapshot yet"

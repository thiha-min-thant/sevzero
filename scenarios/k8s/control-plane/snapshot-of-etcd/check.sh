#!/usr/bin/env bash
# Grades k8s/control-plane/snapshot-of-etcd. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster (it runs etcd's status tool on
# the file, which only reads); stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - a copy of etcd's live database file under that name (the tools refuse
#     it, or its revision is not a snapshot's)
#   - a snapshot from before release-marker was written, or one taken and
#     then outlived by a newer release-marker
#   - an empty or made-up file
#   - restarting or replacing etcd on the way
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
NS=ledger
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
SNAPSHOT=/var/lib/etcd/ledger-snapshot.db
NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
ETCD="etcd-$NODE"
# snapshot_status FILE: what etcdutl says of a snapshot file in the etcd Pod,
# as JSON on one line; nothing if it does not accept the file. Callers read
# the revision out of what is printed and never go by how the command
# exits: etcdctl, asked for a subcommand it no longer has, prints its help
# and exits 0, and that once passed for "there is a snapshot".
snapshot_status() {
  local out
  out=$(kubectl --request-timeout=30s -n kube-system exec "$ETCD" -- etcdutl snapshot status "$1" -w json 2>/dev/null) || true
  printf '%s' "$out" | tr -d '\n'
}
# revision_of STATUS: the revision in that JSON, or nothing.
revision_of() {
  printf '%s' "$1" | sed -n 's/.*"revision":[[:space:]]*\([0-9][0-9]*\).*/\1/p'
}

# 1. etcd is the one that was there, and has not been restarted.
marks=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/etcd}' 2>/dev/null)
state=$(k -n kube-system get pod "$ETCD" -o jsonpath='{.metadata.uid}{"/"}{.status.containerStatuses[0].restartCount}{"|"}{.status.containerStatuses[0].ready}' 2>/dev/null)
if [ "${marks%%|*}" != "$SEV_NONCE" ]; then
  say_fail "namespace $NS is not the one that was there (recreated or missing)"
elif [ "${state%%|*}" != "${marks##*|}" ]; then
  say_fail "the etcd Pod $ETCD was restarted or replaced; a snapshot is taken from a running etcd and changes nothing about it"
elif [ "${state##*|}" != "true" ]; then
  say_fail "the etcd Pod $ETCD is not ready"
fi

# 2. The marker the snapshot has to include: the deployed object, and the
#    revision of etcd at which it was last written.
line=$(k -n "$NS" get configmap release-marker -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.resourceVersion}' 2>/dev/null)
if [ "${line%%|*}" != "$SEV_NONCE" ]; then
  say_fail "ConfigMap release-marker in $NS is not the one that was there (recreated or missing)"
fi
written=${line##*|}

# 3. The snapshot: a file etcd's tools accept, at a revision that is not
#    older than the marker.
if [ "$fail" -eq 0 ]; then
  status=$(snapshot_status "$SNAPSHOT")
  revision=$(revision_of "$status")
  keys=$(printf '%s' "$status" | sed -n 's/.*"totalKey":[[:space:]]*\([0-9][0-9]*\).*/\1/p')
  if [ -z "$revision" ]; then
    say_fail "etcd's tools find no snapshot at $SNAPSHOT in the Pod $ETCD (kubectl -n kube-system exec $ETCD -- etcdutl snapshot status $SNAPSHOT -w table)"
  elif [ "${keys:-0}" -lt 100 ]; then
    say_fail "the file at $SNAPSHOT holds ${keys:-0} keys; a snapshot of this cluster holds hundreds"
  elif [ -z "$written" ] || [ "$revision" -lt "$written" ]; then
    say_fail "the snapshot at $SNAPSHOT is at revision $revision; release-marker was written at revision ${written:-unknown}, after it. Take the snapshot again"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: $SNAPSHOT is a snapshot etcd's tools accept, at revision $revision, which includes release-marker (revision $written); etcd was left alone"

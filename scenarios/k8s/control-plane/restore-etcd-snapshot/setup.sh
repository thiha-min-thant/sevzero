#!/usr/bin/env bash
# Prepares the broken starting state for k8s/control-plane/restore-etcd-snapshot:
# creates Secret ledger-vault-key, immutable ConfigMap ledger-restore-anchor in
# namespace wren, Deployment phoenix-api and Deployment wren-verifier reading
# ledger-vault-key, saves and verifies an etcd snapshot at
# /var/lib/etcd/ledger-backup.db, and then deletes Secret ledger-vault-key so
# wren-verifier logs missing-secret errors.
# Runs on the host with kubectl only, written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
WREN_NS=wren
SNAPSHOT=/var/lib/etcd/ledger-backup.db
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
  kubectl --request-timeout=10s -n "$NS" get all,secret >&2 || true
  kubectl --request-timeout=10s -n "$WREN_NS" get cm >&2 || true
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

NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}') || die "could not read the node's name"
[ -n "$NODE" ] || die "the cluster has no node"
ETCD="etcd-$NODE"

kubectl -n kube-system wait --for=condition=Ready "pod/$ETCD" --timeout="$(budget 120)s" >/dev/null || die "etcd pod $ETCD is not ready"
k -n kube-system exec "$ETCD" -- etcdctl version </dev/null >/dev/null 2>&1 || die "etcdctl does not run in $ETCD"
k -n kube-system exec "$ETCD" -- etcdutl version </dev/null >/dev/null 2>&1 || die "etcdutl does not run in $ETCD"

# 1. Create namespaces, Secret ledger-vault-key, and immutable anchor ConfigMap
#    in wren BEFORE taking the snapshot.
k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create namespaces"

vault_key="vault-key-$(sha256_of "$SEV_NONCE:vault-key" | cut -c1-24)"
k -n "$NS" create secret generic ledger-vault-key "--from-literal=vault-key=$vault_key" >/dev/null || die "could not create Secret ledger-vault-key"
k -n "$NS" annotate secret ledger-vault-key "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag Secret ledger-vault-key"
secret_uid=$(k -n "$NS" get secret ledger-vault-key -o jsonpath='{.metadata.uid}') || die "could not read ledger-vault-key UID"
[ -n "$secret_uid" ] || die "ledger-vault-key UID is empty"

seal=$(sha256_of "$SEV_NONCE:$secret_uid:$vault_key")
{
  cat <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: ledger-restore-anchor
  namespace: $WREN_NS
  annotations:
    ledger.internal/instance: "$SEV_NONCE"
immutable: true
data:
  secret: "$NS/ledger-vault-key"
  seal: "$seal"
EOF
} | k apply -f - >/dev/null || die "could not create immutable ConfigMap ledger-restore-anchor"

anchor_uid=$(k -n "$WREN_NS" get cm ledger-restore-anchor -o jsonpath='{.metadata.uid}') || die "could not read ledger-restore-anchor UID"
[ -n "$anchor_uid" ] || die "ledger-restore-anchor UID is empty"

# Ensure phoenix-api has a strictly later creationTimestamp than the anchor and
# original Secret so post-setup recreations cannot spoof timestamps.
sleep 2

# 2. Deploy phoenix-api and wren-verifier reading ledger-vault-key.
k apply -f manifests/10-phoenix-api.yaml >/dev/null || die "could not apply phoenix-api"
k apply -f manifests/20-wren-verifier.yaml >/dev/null || die "could not apply wren-verifier"

k -n "$NS" annotate deploy phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag deploy/phoenix-api"
k -n "$NS" annotate svc phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag svc/phoenix-api"
k -n "$NS" annotate deploy wren-verifier "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag deploy/wren-verifier"
k -n "$NS" annotate role wren-verifier-secret-reader "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag role/wren-verifier-secret-reader"

k annotate namespace "$NS" "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not mark namespace $NS"
k annotate namespace "$WREN_NS" \
  "ledger.internal/instance=$SEV_NONCE" \
  "ledger.internal/anchor-uid=$(sha256_of "$SEV_NONCE:$anchor_uid")" \
  --overwrite >/dev/null || die "could not mark namespace $WREN_NS"

kubectl -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget 150)s" >/dev/null || die "phoenix-api did not roll out"
kubectl -n "$NS" rollout status deploy/wren-verifier --timeout="$(budget 150)s" >/dev/null || die "wren-verifier did not roll out"

healthy=0
for _ in $(seq 1 20); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  last=$(k -n "$NS" logs deploy/wren-verifier --tail=1 2>/dev/null || true)
  case "$last" in
    *'wren-verifier: ok secret ledger-vault-key present'*) healthy=1; break ;;
  esac
  sleep 2
done
[ "$healthy" -eq 1 ] || die "wren-verifier did not report healthy secret lookup before snapshot (last: ${last:-none})"
mark "workloads healthy and ledger-restore-anchor sealed"

# 3. Save and verify the etcd snapshot while ledger-vault-key is present.
k -n kube-system exec "$ETCD" -- etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  snapshot save "$SNAPSHOT" </dev/null >/dev/null || die "etcdctl snapshot save failed"

status=$(k -n kube-system exec "$ETCD" -- etcdutl snapshot status "$SNAPSHOT" -w json </dev/null 2>/dev/null | tr -d '\n') || true
rev=$(printf '%s' "$status" | sed -n 's/.*"revision":[[:space:]]*\([0-9][0-9]*\).*/\1/p')
keys=$(printf '%s' "$status" | sed -n 's/.*"totalKey":[[:space:]]*\([0-9][0-9]*\).*/\1/p')
[ -n "$rev" ] && [ "${keys:-0}" -ge 100 ] || die "snapshot verification failed at $SNAPSHOT (status: ${status:-empty})"
mark "etcd snapshot saved at $SNAPSHOT (revision $rev, $keys keys)"

# 4. Inject the fault: delete Secret ledger-vault-key and wait for wren-verifier
#    to report missing-secret errors.
k -n "$NS" delete secret ledger-vault-key >/dev/null || die "could not delete Secret ledger-vault-key"

broken=0
for _ in $(seq 1 20); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  last=$(k -n "$NS" logs deploy/wren-verifier --tail=1 2>/dev/null || true)
  case "$last" in
    *'wren-verifier: error secret ledger-vault-key missing'*) broken=1; break ;;
  esac
  sleep 2
done
[ "$broken" -eq 1 ] || die "wren-verifier did not log missing-secret errors after deletion (last: ${last:-none})"
mark "Secret ledger-vault-key deleted; wren-verifier is logging missing-secret errors"

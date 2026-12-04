#!/usr/bin/env bash
# Prepares the starting state for k8s/security/encrypt-secrets-at-rest:
# phoenix-api and Secret ledger-db-creds in namespace ledger, stored in clear
# text in etcd, plus /etc/kubernetes/enc created on the control-plane node.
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
APISERVER="kube-apiserver-$NODE"

# on_node SCRIPT: runs SCRIPT with sh as root in a short-lived pod on the node
# with /etc/kubernetes mounted at /host/etc/kubernetes.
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
        - name: kubernetes
          mountPath: /host/etc/kubernetes
  volumes:
    - name: kubernetes
      hostPath:
        path: /etc/kubernetes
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

kubectl -n kube-system wait --for=condition=Ready "pod/$ETCD" --timeout="$(budget 120)s" >/dev/null || die "etcd pod $ETCD is not ready"
kubectl -n kube-system wait --for=condition=Ready "pod/$APISERVER" --timeout="$(budget 120)s" >/dev/null || die "apiserver pod $APISERVER is not ready"
k -n kube-system exec "$ETCD" -- etcdctl version >/dev/null 2>&1 || die "etcdctl does not run in $ETCD"

flags=$(k -n kube-system get pod "$APISERVER" -o jsonpath='{.spec.containers[0].command}') || die "could not read $APISERVER flags"
case "$flags" in
  *--encryption-provider-config*) die "$APISERVER already has --encryption-provider-config set" ;;
esac

# Prepare /etc/kubernetes/enc on the control-plane node.
on_node '
set -eu
mkdir -p /host/etc/kubernetes/enc
chmod 700 /host/etc/kubernetes/enc
rm -f /host/etc/kubernetes/enc/encryption-config.yaml
' >/dev/null || die "could not create /etc/kubernetes/enc on the control-plane node"
mark "/etc/kubernetes/enc prepared on $NODE"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/10-phoenix-api.yaml >/dev/null || die "could not apply phoenix-api"
k -n "$NS" annotate deploy phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag deploy/phoenix-api"
k -n "$NS" annotate svc phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag svc/phoenix-api"
kubectl -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget 150)s" >/dev/null || die "phoenix-api did not roll out"

db_pass="ledger-db-$(sha256_of "$SEV_NONCE:db-password" | cut -c1-16)"
k -n "$NS" create secret generic ledger-db-creds "--from-literal=password=$db_pass" >/dev/null || die "could not create Secret ledger-db-creds"
k -n "$NS" annotate secret ledger-db-creds "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag Secret ledger-db-creds"

secret_uid=$(k -n "$NS" get secret ledger-db-creds -o jsonpath='{.metadata.uid}') || die "could not read ledger-db-creds UID"
[ -n "$secret_uid" ] || die "ledger-db-creds UID is empty"
etcd_state=$(k -n kube-system get pod "$ETCD" -o jsonpath='{.metadata.uid}{"/"}{.status.containerStatuses[0].restartCount}') || die "could not read $ETCD state"

k annotate namespace "$NS" \
  "ledger.internal/instance=$SEV_NONCE" \
  "ledger.internal/etcd=$etcd_state" \
  "ledger.internal/secret-uid=$(sha256_of "$SEV_NONCE:$secret_uid")" \
  --overwrite >/dev/null || die "could not mark namespace $NS"

# Confirm starting state: Secret value is stored in clear text in etcd.
raw_etcd=$(k -n kube-system exec "$ETCD" -- etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  get /registry/secrets/ledger/ledger-db-creds --print-value-only 2>/dev/null | LC_ALL=C tr -cd '[:print:]') || true
case "$raw_etcd" in
  k8s:enc:*) die "ledger-db-creds is already encrypted in etcd" ;;
  *"$db_pass"*) ;;
  *) die "expected clear-text password for ledger-db-creds in etcd" ;;
esac
mark "ledger-db-creds is stored in clear text in etcd; phoenix-api is up"

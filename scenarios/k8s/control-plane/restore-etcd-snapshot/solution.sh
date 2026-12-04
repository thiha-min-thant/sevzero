#!/usr/bin/env bash
# Reference solution for k8s/control-plane/restore-etcd-snapshot: uses ONLY
# kubectl (no docker exec) to run a short-lived root pod on the control-plane
# node that restores /var/lib/etcd/ledger-backup.db into /var/lib/etcd-restored
# with the cached etcd image's etcdutl, atomically updates
# /etc/kubernetes/manifests/etcd.yaml to mount /var/lib/etcd-restored for
# etcd-data, and waits for etcd, kube-apiserver, Secret ledger-vault-key, and
# wren-verifier to recover. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger
k() { kubectl --request-timeout=60s "$@"; }

NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}')
ETCD="etcd-$NODE"
ETCD_IMG=$(k -n kube-system get pod "$ETCD" -o jsonpath='{.spec.containers[0].image}')

name=wren-etcd-restore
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
  initContainers:
    - name: prep
      image: quay.io/curl/curl:8.22.0
      securityContext:
        runAsUser: 0
      command: ["sh", "-c", "rm -rf /host/var/lib/etcd-restored"]
      volumeMounts:
        - name: var-lib
          mountPath: /host/var/lib
    - name: restore
      image: $ETCD_IMG
      securityContext:
        runAsUser: 0
      command:
        - etcdutl
        - snapshot
        - restore
        - /host/var/lib/etcd/ledger-backup.db
        - --data-dir=/host/var/lib/etcd-restored
      volumeMounts:
        - name: var-lib
          mountPath: /host/var/lib
  containers:
    - name: patch-manifest
      image: quay.io/curl/curl:8.22.0
      securityContext:
        runAsUser: 0
      command: ["sh", "-c"]
      args:
        - |
          set -eu
          manifest=/host/etc/kubernetes/manifests/etcd.yaml
          cp -p "\$manifest" /host/etc/kubernetes/.etcd.yaml.new
          sed 's|path: /var/lib/etcd\$|path: /var/lib/etcd-restored|' "\$manifest" > /host/etc/kubernetes/.etcd.yaml.new
          grep 'path: /var/lib/etcd-restored' /host/etc/kubernetes/.etcd.yaml.new >/dev/null
          mv /host/etc/kubernetes/.etcd.yaml.new "\$manifest"

          # Also bounce kube-apiserver so its watch cache reloads cleanly from
          # the restored (earlier-revision) etcd data directory.
          api=/host/etc/kubernetes/manifests/kube-apiserver.yaml
          cp -p "\$api" /host/etc/kubernetes/.kube-apiserver.yaml.new
          awk '
            /^  annotations:/ {
              print
              print "    ledger.internal/etcd-restored: \"1\""
              next
            }
            { print }
          ' "\$api" > /host/etc/kubernetes/.kube-apiserver.yaml.new
          mv /host/etc/kubernetes/.kube-apiserver.yaml.new "\$api"
      volumeMounts:
        - name: kubernetes
          mountPath: /host/etc/kubernetes
  volumes:
    - name: var-lib
      hostPath:
        path: /var/lib
    - name: kubernetes
      hostPath:
        path: /etc/kubernetes
EOF
} | k apply -f - >/dev/null

# Wait for etcd to restart on /var/lib/etcd-restored, kube-apiserver to reload
# with a fresh watch cache, and etcdctl endpoint health + Secret ledger-vault-key
# to confirm the restored cluster is serving live requests.
ready_all=0
hp=""
uid=""
health=""
for _ in $(seq 1 75); do
  live=$(kubectl --request-timeout=5s get --raw /readyz 2>/dev/null || true)
  if [ "$live" = "ok" ]; then
    uid=$(kubectl --request-timeout=5s -n "$NS" get secret ledger-vault-key -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
    hp=$(kubectl --request-timeout=5s -n kube-system get pod "$ETCD" -o jsonpath='{.spec.volumes[?(@.name=="etcd-data")].hostPath.path}' 2>/dev/null || true)
    if [ -n "$uid" ] && [ "$hp" = "/var/lib/etcd-restored" ]; then
      health=$(kubectl --request-timeout=10s -n kube-system exec "$ETCD" -- etcdctl \
        --endpoints=https://127.0.0.1:2379 \
        --cacert=/etc/kubernetes/pki/etcd/ca.crt \
        --cert=/etc/kubernetes/pki/etcd/server.crt \
        --key=/etc/kubernetes/pki/etcd/server.key \
        endpoint health </dev/null 2>&1 || true)
      case "$health" in
        *'is healthy'*) ready_all=1; break ;;
      esac
    fi
  fi
  sleep 2
done
[ "$ready_all" -eq 1 ] || { echo "solution: timed out waiting for restored etcd and Secret ledger-vault-key (hp=${hp:-none}, secret_uid=${uid:-none})" >&2; exit 1; }

# Wait for wren-verifier to report a healthy lookup after recovery.
for _ in $(seq 1 20); do
  last=$(kubectl --request-timeout=10s -n "$NS" logs deploy/wren-verifier --tail=1 2>/dev/null || true)
  case "$last" in
    *'wren-verifier: ok secret ledger-vault-key present'*) exit 0 ;;
  esac
  sleep 2
done
echo "solution: timed out waiting for wren-verifier healthy log (last: ${last:-none})" >&2
exit 1

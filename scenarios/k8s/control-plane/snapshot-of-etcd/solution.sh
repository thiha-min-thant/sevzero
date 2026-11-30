#!/usr/bin/env bash
# Reference solution for k8s/control-plane/snapshot-of-etcd: etcdctl in the
# etcd Pod, with the endpoint and the certificate files its own command line
# names. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

node=$(kubectl --request-timeout=20s get nodes -o jsonpath='{.items[0].metadata.name}')
kubectl --request-timeout=60s -n kube-system exec "etcd-$node" -- etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  snapshot save /var/lib/etcd/ledger-snapshot.db
kubectl --request-timeout=30s -n kube-system exec "etcd-$node" -- etcdutl snapshot status /var/lib/etcd/ledger-snapshot.db -w table \
  || kubectl --request-timeout=30s -n kube-system exec "etcd-$node" -- etcdctl snapshot status /var/lib/etcd/ledger-snapshot.db -w table

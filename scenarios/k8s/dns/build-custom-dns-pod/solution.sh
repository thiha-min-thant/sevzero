#!/usr/bin/env bash
# Reference solution for k8s/dns/build-custom-dns-pod:
# Creates Pod phoenix-resolver in namespace ledger with dnsPolicy: None and
# dnsConfig pointing at kube-dns, search domain ledger.svc.cluster.local, and
# ndots: 2, then waits for it to be Ready.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
k() { kubectl --request-timeout=60s "$@"; }

kube_dns_ip=$(k -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}')

cat <<EOF | k apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: phoenix-resolver
  namespace: ledger
spec:
  dnsPolicy: None
  dnsConfig:
    nameservers:
      - $kube_dns_ip
    searches:
      - ledger.svc.cluster.local
    options:
      - name: ndots
        value: "2"
  containers:
    - name: resolver
      image: registry.k8s.io/e2e-test-images/agnhost:2.57
      args: ["pause"]
EOF

kubectl -n ledger wait --for=condition=Ready pod/phoenix-resolver --timeout=90s >/dev/null

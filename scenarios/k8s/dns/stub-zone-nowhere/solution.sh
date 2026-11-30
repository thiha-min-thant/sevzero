#!/usr/bin/env bash
# Reference fix for k8s/dns/stub-zone-nowhere: correct the forward address of
# the partner.internal block and restart CoreDNS so that it takes effect at
# once. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
k() { kubectl --request-timeout=60s "$@"; }

right=$(k -n wren get svc wren-dns -o jsonpath='{.spec.clusterIP}')
corefile=$(k -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' \
  | sed "s/^\([[:space:]]*forward[[:space:]][[:space:]]*\.[[:space:]][[:space:]]*\)10\.96\.53\.35[[:space:]]*$/\1$right/")
k -n kube-system create configmap coredns --from-literal=Corefile="$corefile" --dry-run=client -o yaml \
  | k -n kube-system replace -f -
k -n kube-system rollout restart deploy/coredns
kubectl -n kube-system rollout status deploy/coredns --timeout=110s

for _ in $(seq 1 15); do
  if k -n ledger logs deploy/phoenix-reporter --tail=1 2>/dev/null | grep 'partner=ok cluster=ok' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: phoenix-reporter did not recover" >&2
k -n ledger logs deploy/phoenix-reporter --tail=5 >&2 || true
exit 1

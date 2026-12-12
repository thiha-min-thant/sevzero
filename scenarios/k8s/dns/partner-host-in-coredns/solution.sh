#!/usr/bin/env bash
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

base=$(kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}')
patched=$(printf '%s\n' "$base" | awk '
  /kubernetes cluster\.local/ && !done {
    print "        hosts {"
    print "            10.96.77.20 ledger-partner.internal"
    print "            fallthrough"
    print "        }"
    print "        rewrite name regex .*\\.ledger\\.test phoenix-api.ledger.svc.cluster.local"
    done = 1
  }
  { print }
')

kubectl -n kube-system create configmap coredns \
  --from-literal=Corefile="$patched" \
  --dry-run=client -o yaml \
  | kubectl -n kube-system replace -f - >/dev/null

kubectl -n kube-system rollout restart deploy/coredns >/dev/null
kubectl -n kube-system rollout status deploy/coredns --timeout=120s >/dev/null

for _ in $(seq 1 30); do
  line=$(kubectl -n ledger logs deploy/wren-probe --tail=1 2>/dev/null || true)
  if [ "$line" = "partner=ok rewrite=ok cluster=ok" ]; then
    exit 0
  fi
  sleep 2
done

echo "solution: wren-probe did not report partner=ok rewrite=ok cluster=ok (last: ${line:-none})" >&2
exit 1

#!/usr/bin/env bash
# Reference fix: add the new root to the bundle, keep the old one; then
# mount the bundle as a directory instead of a subPath copy so the reporter
# picks up updates, and let it roll out.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
kubectl -n "$NS" get configmap ledger-ca-bundle -o jsonpath='{.data.ca\.crt}' > "$work/bundle.pem"
kubectl -n pki get configmap ledger-root-ca-g2 -o jsonpath='{.data.ledger-root-ca-g2\.pem}' >> "$work/bundle.pem"
kubectl -n "$NS" create configmap ledger-ca-bundle --from-file=ca.crt="$work/bundle.pem" --dry-run=client -o yaml \
  | kubectl -n "$NS" apply -f - >/dev/null

kubectl -n "$NS" patch deploy phoenix-reporter --type=json -p='[
  {"op": "replace", "path": "/spec/template/spec/containers/0/volumeMounts/0",
   "value": {"name": "ca", "mountPath": "/etc/ledger-ca", "readOnly": true}}
]' >/dev/null
kubectl -n "$NS" rollout status deploy/phoenix-reporter --timeout=120s >/dev/null

for _ in $(seq 1 30); do
  recent=$(kubectl -n "$NS" logs deploy/phoenix-reporter --tail=4 2>/dev/null || true)
  if printf '%s\n' "$recent" | grep 'phoenix-gateway ok' >/dev/null && printf '%s\n' "$recent" | grep 'phoenix-archive ok' >/dev/null; then
    exit 0
  fi
  sleep 3
done
echo "solution: the reporter did not recover (last lines: ${recent:-none})" >&2
exit 1

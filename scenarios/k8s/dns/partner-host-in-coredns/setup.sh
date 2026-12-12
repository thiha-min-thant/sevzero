#!/usr/bin/env bash
# Baseline setup for k8s/dns/partner-host-in-coredns: deploys phoenix-api,
# phoenix-partner (10.96.77.20), and wren-probe, records salted UID hashes on
# Namespace/ledger, and confirms baseline log shows partner=fail rewrite=fail cluster=ok.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
k() { kubectl --request-timeout=60s "$@"; }
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | cut -c1-16
  else
    printf '%s' "$1" | shasum -a 256 | cut -c1-16
  fi
}
die() {
  echo "setup: $*" >&2
  kubectl --request-timeout=10s -n "$NS" get all >&2 || true
  exit 1
}

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace"
k apply -f manifests/10-backends.yaml -f manifests/20-wren-probe.yaml >/dev/null || die "could not apply workloads"

kubectl -n "$NS" rollout status deploy/phoenix-api --timeout=120s >/dev/null || die "phoenix-api did not roll out"
kubectl -n "$NS" rollout status deploy/phoenix-partner --timeout=120s >/dev/null || die "phoenix-partner did not roll out"
kubectl -n "$NS" rollout status deploy/wren-probe --timeout=120s >/dev/null || die "wren-probe did not roll out"

probe_pod_uid=$(k -n "$NS" get pod -l app=wren-probe -o jsonpath='{.items[0].metadata.uid}')
probe_dep_uid=$(k -n "$NS" get deploy wren-probe -o jsonpath='{.metadata.uid}')
api_svc_uid=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.uid}')
partner_svc_uid=$(k -n "$NS" get svc phoenix-partner -o jsonpath='{.metadata.uid}')

k annotate namespace "$NS" \
  "ledger.internal/probe-pod-hash=$(sha256_of "${probe_pod_uid}:${SEV_NONCE}")" \
  "ledger.internal/probe-dep-hash=$(sha256_of "${probe_dep_uid}:${SEV_NONCE}")" \
  "ledger.internal/api-svc-hash=$(sha256_of "${api_svc_uid}:${SEV_NONCE}")" \
  "ledger.internal/partner-svc-hash=$(sha256_of "${partner_svc_uid}:${SEV_NONCE}")" \
  --overwrite >/dev/null || die "could not record salted UID hashes"

for _ in $(seq 1 20); do
  line=$(k -n "$NS" logs deploy/wren-probe --tail=1 2>/dev/null || true)
  if [ "$line" = "partner=fail rewrite=fail cluster=ok" ]; then
    exit 0
  fi
  sleep 2
done

die "baseline probe log never showed 'partner=fail rewrite=fail cluster=ok' (last: ${line:-none})"

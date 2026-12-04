#!/usr/bin/env bash
# Prepares k8s/supply-chain/scan-running-images: deploys wren-scanner (Trivy)
# in namespace wren, deploys three digest-pinned Deployments in namespace ledger
# (one carrying CRITICAL CVE-2024-37371), pre-warms the Trivy vulnerability DB,
# and verifies the scanner reproduces CVE-2024-37371 on the affected image.
# Runs on the host with kubectl only, written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
SCAN_NS=wren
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
  kubectl --request-timeout=10s -n "$SCAN_NS" get all >&2 || true
  kubectl --request-timeout=10s -n "$NS" get all >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create namespaces"
k apply -f manifests/10-wren-scanner.yaml >/dev/null || die "could not apply wren-scanner"
k apply -f manifests/20-phoenix-api.yaml -f manifests/30-phoenix-fetcher.yaml -f manifests/40-phoenix-relay.yaml >/dev/null \
  || die "could not apply ledger workloads"

# Stamp every Deployment once so metadata.generation is 2 on all four.
k -n "$SCAN_NS" annotate deploy wren-scanner "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag wren-scanner"
k -n "$NS" annotate deploy phoenix-api phoenix-fetcher phoenix-relay "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag ledger Deployments"

kubectl -n "$SCAN_NS" rollout status deploy/wren-scanner --timeout="$(budget 150)s" >/dev/null \
  || die "wren-scanner did not roll out"
for d in phoenix-api phoenix-fetcher phoenix-relay; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 150)s" >/dev/null \
    || die "$d did not roll out"
done
mark "all four Deployments rolled out"

# Pre-warm the Trivy vulnerability DB from ghcr.io (no Docker Hub pulls).
db_ok=0
for _ in 1 2 3; do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if kubectl --request-timeout=120s -n "$SCAN_NS" exec deploy/wren-scanner -- \
       trivy image --download-db-only --db-repository ghcr.io/aquasecurity/trivy-db \
       --cache-dir /var/cache/trivy --no-progress >/dev/null 2>&1; then
    db_ok=1
    break
  fi
  sleep 3
done
[ "$db_ok" -eq 1 ] || die "could not download Trivy vulnerability DB into wren-scanner"
mark "Trivy vulnerability DB cached in wren-scanner"

# Confirm the symptom: the affected Deployment's image reports CVE-2024-37371.
vuln_img=$(k -n "$NS" get deploy phoenix-fetcher -o jsonpath='{.spec.template.spec.containers[0].image}')
scan_out=$(kubectl --request-timeout=90s -n "$SCAN_NS" exec deploy/wren-scanner -- \
  trivy image --skip-db-update --cache-dir /var/cache/trivy \
  --scanners vuln --severity CRITICAL --no-progress --format table "$vuln_img" 2>&1 || true)
if ! printf '%s\n' "$scan_out" | grep 'CVE-2024-37371' >/dev/null; then
  die "Trivy did not report CVE-2024-37371 on $vuln_img: $scan_out"
fi
mark "symptom verified: CVE-2024-37371 detected in ledger"

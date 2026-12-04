#!/usr/bin/env bash
# Reference solution for k8s/supply-chain/scan-running-images.
# Scans every Deployment image in namespace ledger using deploy/wren-scanner,
# upgrades only the Deployment affected by CVE-2024-37371, and waits for rollout.
# Used only by sev validate. Written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger
SCAN_NS=wren
PATCHED_IMAGE="quay.io/curl/curl:8.22.0"

deploys=$(kubectl --request-timeout=30s -n "$NS" get deploy \
  -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.spec.template.spec.containers[0].name}{"|"}{.spec.template.spec.containers[0].image}{"\n"}{end}')

updated=0
while IFS='|' read -r dname cname img; do
  [ -z "$dname" ] && continue
  out=$(kubectl --request-timeout=60s -n "$SCAN_NS" exec deploy/wren-scanner -- \
    trivy image --skip-db-update --cache-dir /var/cache/trivy \
    --scanners vuln --severity CRITICAL --no-progress --format table "$img" 2>&1 || true)
  if printf '%s\n' "$out" | grep 'CVE-2024-37371' >/dev/null; then
    kubectl --request-timeout=30s -n "$NS" set image "deploy/$dname" "$cname=$PATCHED_IMAGE" >/dev/null
    kubectl --request-timeout=60s -n "$NS" rollout status "deploy/$dname" --timeout=120s >/dev/null
    for _ in $(seq 1 30); do
      cnt=$(kubectl --request-timeout=20s -n "$NS" get pods -l "app=$dname" --no-headers 2>/dev/null | wc -l | tr -d ' ')
      if [ "$cnt" = "1" ]; then break; fi
      sleep 1
    done
    updated=$(( updated + 1 ))
  fi
done <<EOT
$deploys
EOT

if [ "$updated" -ne 1 ]; then
  echo "solution: expected to remediate 1 affected Deployment, updated $updated" >&2
  exit 1
fi

#!/usr/bin/env bash
# Reference solution for k8s/networking/guided-service-triage.
# Runs on the host with kubectl only, written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

NS=ledger
k() { kubectl --request-timeout=60s "$@"; }

# Step 1: inspect pod label and record tier in ConfigMap triage-notes.
tier=$(k -n "$NS" get pods -l app=phoenix-reporter -o jsonpath='{.items[0].metadata.labels.tier}')
k -n "$NS" create configmap triage-notes "--from-literal=tier=$tier" --dry-run=client -o yaml | k apply -f - >/dev/null

# Step 2: fix the Service selector in place.
k -n "$NS" patch svc phoenix-reporter --type=merge -p "{\"spec\":{\"selector\":{\"app\":\"phoenix-reporter\",\"tier\":\"$tier\"}}}" >/dev/null

# Step 3: wait for endpoints and live traffic from phoenix-gateway.
i=0
while [ "$i" -lt 20 ]; do
  ep_ips=$(k -n "$NS" get endpoints phoenix-reporter -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null || true)
  if [ -n "$ep_ips" ] \
    && k -n "$NS" logs deploy/phoenix-gateway --tail=5 2>/dev/null | grep 'ok: phoenix-reporter answered' >/dev/null; then
    exit 0
  fi
  sleep 3
  i=$((i + 1))
done

echo "solution: phoenix-gateway never logged a 200 from phoenix-reporter" >&2
exit 1

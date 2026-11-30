#!/usr/bin/env bash
# Reference solution for k8s/extensions/schedule-a-report. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: ledger.internal/v1
kind: ReportSchedule
metadata:
  name: nightly-settlement
  namespace: ledger
spec:
  schedule: "30 2 * * *"
  format: parquet
  owner: settlement
  retentionDays: 30
EOF
kubectl --request-timeout=20s -n ledger get reportschedules

#!/usr/bin/env bash
# Reference solution for k8s/workloads/reindex-in-parallel. Used only by sev
# validate; it waits for the six runs.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: batch/v1
kind: Job
metadata:
  name: phoenix-reindex
  namespace: ledger
spec:
  completions: 6
  parallelism: 2
  backoffLimit: 3
  activeDeadlineSeconds: 150
  ttlSecondsAfterFinished: 600
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: reindex
          image: quay.io/curl/curl:8.22.0
          command:
            - sh
            - -c
            - curl -fsS --max-time 5 http://phoenix-api.ledger.svc.cluster.local:8080/hostname && echo && sleep 4
EOF
kubectl -n "$NS" wait --for=condition=complete job/phoenix-reindex --timeout=140s

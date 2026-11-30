#!/usr/bin/env bash
# Reference solution for k8s/upgrades/removed-api-versions: the three stored
# objects, rewritten for the API versions served today. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: batch/v1
kind: CronJob
metadata:
  name: phoenix-report
  namespace: ledger
spec:
  schedule: "*/15 * * * *"
  concurrencyPolicy: Forbid
  successfulJobsHistoryLimit: 1
  jobTemplate:
    spec:
      template:
        spec:
          restartPolicy: Never
          containers:
            - name: report
              image: quay.io/curl/curl:8.22.0
              command:
                - sh
                - -c
                - curl -fsS --max-time 5 http://phoenix-api.ledger.svc.cluster.local:8080/hostname
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: phoenix-api
  namespace: ledger
spec:
  minAvailable: 1
  selector:
    matchLabels:
      app: phoenix-api
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: phoenix-api
  namespace: ledger
spec:
  ingressClassName: nginx
  rules:
    - host: phoenix.ledger.example
      http:
        paths:
          - path: /api
            pathType: Prefix
            backend:
              service:
                name: phoenix-api
                port:
                  number: 8080
EOF

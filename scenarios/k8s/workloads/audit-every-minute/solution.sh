#!/usr/bin/env bash
# Reference solution for k8s/workloads/audit-every-minute. Used only by sev
# validate; it waits for the first run, which starts at the next full minute.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: batch/v1
kind: CronJob
metadata:
  name: phoenix-audit
  namespace: ledger
spec:
  schedule: "* * * * *"
  concurrencyPolicy: Forbid
  successfulJobsHistoryLimit: 2
  failedJobsHistoryLimit: 1
  jobTemplate:
    spec:
      activeDeadlineSeconds: 20
      backoffLimit: 0
      template:
        spec:
          restartPolicy: Never
          securityContext:
            runAsNonRoot: true
            runAsUser: 1000
            runAsGroup: 1000
            seccompProfile:
              type: RuntimeDefault
          containers:
            - name: audit
              image: quay.io/curl/curl:8.22.0
              command:
                - curl
                - -fsS
                - --max-time
                - "5"
                - http://phoenix-api.ledger.svc.cluster.local:8080/hostname
              resources:
                requests:
                  cpu: 10m
                  memory: 16Mi
                limits:
                  cpu: 100m
                  memory: 64Mi
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities:
                  drop: ["ALL"]
EOF

for _ in $(seq 1 50); do
  done_runs=$(kubectl --request-timeout=20s -n "$NS" get jobs -o jsonpath='{.items[*].status.succeeded}' 2>/dev/null || true)
  case " $done_runs " in
    *" 1 "*) exit 0 ;;
  esac
  sleep 3
done
echo "solution: no run of phoenix-audit succeeded in time" >&2
kubectl --request-timeout=20s -n "$NS" get cronjob,jobs,pods >&2 || true
exit 1

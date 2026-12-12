#!/usr/bin/env bash
# Reference solution for k8s/networking/build-readiness-gate:
# Patches Deployment phoenix-api to add an HTTP readinessProbe on /ready:8080
# and waits for the rollout to complete and old pods to terminate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
k() { kubectl --request-timeout=60s "$@"; }

k -n ledger patch deploy phoenix-api --type=strategic -p '{
  "spec": {
    "template": {
      "spec": {
        "containers": [
          {
            "name": "api",
            "readinessProbe": {
              "httpGet": {
                "path": "/ready",
                "port": 8080
              },
              "initialDelaySeconds": 2,
              "periodSeconds": 2
            }
          }
        ]
      }
    }
  }
}' >/dev/null

kubectl -n ledger rollout status deploy/phoenix-api --timeout=120s >/dev/null

for _ in $(seq 1 20); do
  term=$(k -n ledger get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"\n"}{end}' 2>/dev/null | awk 'NF {n++} END {print n+0}')
  if [ "$term" -eq 0 ]; then
    exit 0
  fi
  sleep 2
done
echo "solution: terminating phoenix-api pods did not finish in time" >&2
exit 1

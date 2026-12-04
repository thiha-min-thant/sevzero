#!/usr/bin/env bash
# Reference fix for k8s/resources/hpa-not-scaling. Used only by sev validate.
# Sets requests.cpu=50m on Deployment/phoenix-api and maxReplicas=4 on
# HorizontalPodAutoscaler/phoenix-api-hpa in place, then waits for HPA to
# compute live utilization and scale phoenix-api above 1 Ready replica.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s -n "$NS" set resources deploy/phoenix-api -c api --requests=cpu=50m
kubectl --request-timeout=60s -n "$NS" rollout status deploy/phoenix-api --timeout=90s
kubectl --request-timeout=60s -n "$NS" patch hpa phoenix-api-hpa --type=merge -p '{"spec":{"maxReplicas":4}}'

for _ in $(seq 1 40); do
  line=$(kubectl --request-timeout=20s -n "$NS" get hpa phoenix-api-hpa \
    -o jsonpath='{.status.conditions[?(@.type=="ScalingActive")].status}|{.status.currentReplicas}|{.status.currentMetrics[*].resource.current.averageUtilization}' 2>/dev/null || true)
  IFS='|' read -r active cur util <<EOT
$line
EOT
  ready=$(kubectl --request-timeout=20s -n "$NS" get deploy phoenix-api -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)
  avail=$(kubectl --request-timeout=20s -n "$NS" get deploy phoenix-api -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true)
  if [ "$active" = "True" ] && [ -n "$util" ] && [ "${cur:-0}" -ge 2 ] && [ "${ready:-0}" -ge 2 ] && [ "${avail:-0}" -ge 2 ]; then
    # Confirm rollout of the 50m pod template is fully complete across active pods.
    bad_cpu=$(kubectl --request-timeout=20s -n "$NS" get pods -l app=phoenix-api \
      -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}|{.spec.containers[0].resources.requests.cpu}{"\n"}{end}' 2>/dev/null \
      | grep '^|' | grep -v '^|50m$' | grep -c . || true)
    if [ "$bad_cpu" -eq 0 ]; then
      echo "solution: phoenix-api-hpa ScalingActive=True (util=${util}%, currentReplicas=${cur}, ready=${ready})"
      exit 0
    fi
  fi
  sleep 3
done

echo "solution: phoenix-api-hpa did not scale phoenix-api above 1 Ready replica in time" >&2
kubectl --request-timeout=10s -n "$NS" describe hpa phoenix-api-hpa >&2 || true
kubectl --request-timeout=10s -n "$NS" top pods >&2 || true
exit 1

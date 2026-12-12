#!/usr/bin/env bash
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

kubectl apply -f - >/dev/null <<'EOF'
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: phoenix-reporter-hpa
  namespace: ledger
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: phoenix-reporter
  minReplicas: 2
  maxReplicas: 5
  metrics:
    - type: Resource
      resource:
        name: cpu
        target:
          type: Utilization
          averageUtilization: 50
  behavior:
    scaleDown:
      stabilizationWindowSeconds: 120
EOF

for _ in $(seq 1 60); do
  active=$(kubectl -n ledger get hpa.v2.autoscaling phoenix-reporter-hpa -o jsonpath='{.status.conditions[?(@.type=="ScalingActive")].status}' 2>/dev/null || true)
  util=$(kubectl -n ledger get hpa.v2.autoscaling phoenix-reporter-hpa -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization}' 2>/dev/null || true)
  ready=$(kubectl -n ledger get deploy phoenix-reporter -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)
  if [ "$active" = "True" ] && [ -n "$util" ] && [ "${ready:-0}" -ge 2 ]; then
    exit 0
  fi
  sleep 2
done

echo "solution: phoenix-reporter-hpa did not become ScalingActive with >= 2 ready replicas" >&2
kubectl -n ledger get hpa,deploy,pods >&2 || true
exit 1

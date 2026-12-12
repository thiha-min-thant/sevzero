#!/usr/bin/env bash
# Grades k8s/resources/build-an-autoscaler: verifies autoscaling/v2 HPA
# phoenix-reporter-hpa spec, live ScalingActive=True and scaled replicas under
# load, and untouched collateral objects. Read-only, bash 3.2 compatible.
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"

NS=ledger
FAIL=0
say_fail() {
  echo "FAIL: $*"
  FAIL=1
}
k() { kubectl --request-timeout=30s "$@"; }
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | cut -c1-16
  else
    printf '%s' "$1" | shasum -a 256 | cut -c1-16
  fi
}

# 1. Verify HPA phoenix-reporter-hpa exists and matches brief spec
if ! k -n "$NS" get hpa.v2.autoscaling phoenix-reporter-hpa >/dev/null 2>&1; then
  say_fail "HorizontalPodAutoscaler ledger/phoenix-reporter-hpa (autoscaling/v2) does not exist"
else
  ref_kind=$(k -n "$NS" get hpa.v2.autoscaling phoenix-reporter-hpa -o jsonpath='{.spec.scaleTargetRef.kind}' 2>/dev/null || true)
  ref_name=$(k -n "$NS" get hpa.v2.autoscaling phoenix-reporter-hpa -o jsonpath='{.spec.scaleTargetRef.name}' 2>/dev/null || true)
  min_rep=$(k -n "$NS" get hpa.v2.autoscaling phoenix-reporter-hpa -o jsonpath='{.spec.minReplicas}' 2>/dev/null || true)
  max_rep=$(k -n "$NS" get hpa.v2.autoscaling phoenix-reporter-hpa -o jsonpath='{.spec.maxReplicas}' 2>/dev/null || true)
  m_type=$(k -n "$NS" get hpa.v2.autoscaling phoenix-reporter-hpa -o jsonpath='{.spec.metrics[0].type}' 2>/dev/null || true)
  m_res=$(k -n "$NS" get hpa.v2.autoscaling phoenix-reporter-hpa -o jsonpath='{.spec.metrics[0].resource.name}' 2>/dev/null || true)
  m_ttype=$(k -n "$NS" get hpa.v2.autoscaling phoenix-reporter-hpa -o jsonpath='{.spec.metrics[0].resource.target.type}' 2>/dev/null || true)
  m_util=$(k -n "$NS" get hpa.v2.autoscaling phoenix-reporter-hpa -o jsonpath='{.spec.metrics[0].resource.target.averageUtilization}' 2>/dev/null || true)
  stab=$(k -n "$NS" get hpa.v2.autoscaling phoenix-reporter-hpa -o jsonpath='{.spec.behavior.scaleDown.stabilizationWindowSeconds}' 2>/dev/null || true)

  if [ "$ref_kind" != "Deployment" ] || [ "$ref_name" != "phoenix-reporter" ]; then
    say_fail "phoenix-reporter-hpa must target Deployment/phoenix-reporter (got ${ref_kind:-none}/${ref_name:-none})"
  fi
  if [ "$min_rep" != "2" ]; then
    say_fail "phoenix-reporter-hpa minReplicas must be 2 (got '${min_rep:-unset}')"
  fi
  if [ "$max_rep" != "5" ]; then
    say_fail "phoenix-reporter-hpa maxReplicas must be 5 (got '${max_rep:-unset}')"
  fi
  if [ "$m_type" != "Resource" ] || [ "$m_res" != "cpu" ] || [ "$m_ttype" != "Utilization" ] || [ "$m_util" != "50" ]; then
    say_fail "phoenix-reporter-hpa must target CPU Resource Utilization 50% (got type=${m_type:-none}, resource=${m_res:-none}, target=${m_ttype:-none}:${m_util:-none})"
  fi
  if [ "$stab" != "120" ]; then
    say_fail "phoenix-reporter-hpa behavior.scaleDown.stabilizationWindowSeconds must be 120 (got '${stab:-unset}')"
  fi

  # 2. Live scaling behavior
  scaling_active=$(k -n "$NS" get hpa.v2.autoscaling phoenix-reporter-hpa -o jsonpath='{.status.conditions[?(@.type=="ScalingActive")].status}' 2>/dev/null || true)
  desired_rep=$(k -n "$NS" get hpa.v2.autoscaling phoenix-reporter-hpa -o jsonpath='{.status.desiredReplicas}' 2>/dev/null || true)
  current_rep=$(k -n "$NS" get hpa.v2.autoscaling phoenix-reporter-hpa -o jsonpath='{.status.currentReplicas}' 2>/dev/null || true)
  current_util=$(k -n "$NS" get hpa.v2.autoscaling phoenix-reporter-hpa -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization}' 2>/dev/null || true)
  if [ "$scaling_active" != "True" ]; then
    say_fail "phoenix-reporter-hpa ScalingActive is '${scaling_active:-unknown}', want True"
  fi
  if [ -z "$current_util" ]; then
    say_fail "phoenix-reporter-hpa has not reported live CPU utilization from metrics-server"
  fi
  if [ "${desired_rep:-0}" -lt 2 ] || [ "${desired_rep:-0}" -gt 5 ]; then
    say_fail "phoenix-reporter-hpa desiredReplicas is ${desired_rep:-0}, want between 2 and 5"
  fi
  if [ "${current_rep:-0}" -lt 2 ]; then
    say_fail "phoenix-reporter-hpa currentReplicas is ${current_rep:-0}, want >= 2"
  fi
fi

# 3. Collateral integrity via salted UID hashes
rep_uid=$(k -n "$NS" get deploy phoenix-reporter -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
svc_uid=$(k -n "$NS" get svc phoenix-reporter -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
soak_uid=$(k -n "$NS" get deploy wren-soak -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
ns_rep_h=$(k get ns "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/reporter-hash}' 2>/dev/null || true)
ns_svc_h=$(k get ns "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/service-hash}' 2>/dev/null || true)
ns_soak_h=$(k get ns "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/soak-hash}' 2>/dev/null || true)

if [ -z "$rep_uid" ] || [ "$(sha256_of "${rep_uid}:${SEV_NONCE}")" != "$ns_rep_h" ]; then
  say_fail "Deployment ledger/phoenix-reporter was recreated or deleted"
else
  rep_img=$(k -n "$NS" get deploy phoenix-reporter -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
  rep_cpu=$(k -n "$NS" get deploy phoenix-reporter -o jsonpath='{.spec.template.spec.containers[0].resources.requests.cpu}' 2>/dev/null || true)
  rep_ready=$(k -n "$NS" get deploy phoenix-reporter -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)
  if [ "$rep_img" != "quay.io/curl/curl:8.22.0" ] || [ "$rep_cpu" != "50m" ]; then
    say_fail "Deployment ledger/phoenix-reporter container image or cpu request was modified (image=${rep_img}, cpu=${rep_cpu})"
  fi
  if [ "${rep_ready:-0}" -lt 2 ]; then
    say_fail "Deployment ledger/phoenix-reporter has ${rep_ready:-0} ready replicas, want >= 2"
  fi
fi

if [ -z "$svc_uid" ] || [ "$(sha256_of "${svc_uid}:${SEV_NONCE}")" != "$ns_svc_h" ]; then
  say_fail "Service ledger/phoenix-reporter was modified or deleted"
fi
if [ -z "$soak_uid" ] || [ "$(sha256_of "${soak_uid}:${SEV_NONCE}")" != "$ns_soak_h" ]; then
  say_fail "Deployment ledger/wren-soak was recreated or deleted"
else
  soak_ready=$(k -n "$NS" get deploy wren-soak -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)
  if [ "${soak_ready:-0}" -lt 1 ]; then
    say_fail "Deployment ledger/wren-soak is not running"
  fi
fi

ms_ready=$(k -n kube-system get deploy metrics-server -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)
if [ "${ms_ready:-0}" -lt 1 ]; then
  say_fail "kube-system/metrics-server is not ready"
fi

if [ "$FAIL" -eq 0 ]; then
  echo "OK: phoenix-reporter-hpa (autoscaling/v2) is ScalingActive=True with ${rep_ready} ready replicas and 120s scale-down stabilization"
fi
exit "$FAIL"

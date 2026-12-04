#!/usr/bin/env bash
# Grades k8s/resources/hpa-not-scaling. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - manually running `kubectl scale deploy/phoenix-api --replicas=3` while HPA
#     is still broken (ScalingActive != True or missing currentMetrics)
#   - setting requests.cpu on phoenix-api without raising maxReplicas to 4
#   - raising maxReplicas without setting requests.cpu to 50m (or setting another value)
#   - lowering averageUtilization (e.g. to 10%) or changing minReplicas
#   - deleting and recreating Deployment phoenix-api or HPA phoenix-api-hpa
#   - editing phoenix-api's image/command or adding a container
#   - modifying or scaling wren-load, Service phoenix-api, or metrics-server
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR" || exit 2

NS=ledger
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

from_manifest() {
  kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null
}

# 1. Collateral: metrics-server, wren-load and Service phoenix-api.
ms_avail=$(k -n kube-system get deploy metrics-server -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
api_avail=$(k get apiservice v1beta1.metrics.k8s.io -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null)
if [ "${ms_avail:-0}" -lt 1 ] || [ "$api_avail" != "True" ]; then
  say_fail "metrics-server in kube-system or APIService v1beta1.metrics.k8s.io is unavailable (availableReplicas=${ms_avail:-0}, APIService=${api_avail:-missing}); it is platform collateral and must stay healthy"
fi

wren_line=$(k -n "$NS" get deploy wren-load -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}{"|"}{.status.availableReplicas}' 2>/dev/null)
IFS='|' read -r wren_nonce wren_gen wren_rep wren_avail <<EOT
$wren_line
EOT
if [ "$wren_nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment wren-load in $NS is missing or was recreated; leave the load generator untouched"
elif [ "$wren_gen" != "2" ] || [ "$wren_rep" != "1" ] || [ "${wren_avail:-0}" -lt 1 ]; then
  say_fail "Deployment wren-load in $NS was changed or is unavailable (generation=${wren_gen:-unset}, replicas=${wren_rep:-0}, available=${wren_avail:-0}); leave it untouched"
fi

svc_line=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$svc_line" != "$SEV_NONCE|ClusterIP|{\"app\":\"phoenix-api\"}|8080" ]; then
  say_fail "Service phoenix-api in $NS was modified or recreated (now: ${svc_line:-missing}); leave it untouched"
fi

# 2. Deployment phoenix-api: edited in place, same image and command, requests.cpu == 50m.
api_line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.template.spec.containers[*].name}{"|"}{.spec.template.spec.containers[0].resources.requests.cpu}{"|"}{.status.readyReplicas}{"|"}{.status.availableReplicas}' 2>/dev/null)
IFS='|' read -r api_nonce api_containers api_req_cpu api_ready api_avail <<EOT
$api_line
EOT
if [ "$api_nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-api in $NS is missing or was recreated; edit it in place"
else
  if [ "$api_containers" != "api" ]; then
    say_fail "Deployment phoenix-api must keep only its single container 'api' (now: ${api_containers:-none})"
  fi
  ref_fields='{.spec.template.spec.containers[*].image}{"|"}{.spec.template.spec.containers[0].command}'
  ref_api=$(from_manifest manifests/10-phoenix-api.yaml "$ref_fields")
  if [ -z "$ref_api" ]; then
    echo "check: could not read phoenix-api from manifests/10-phoenix-api.yaml" >&2
    exit 2
  fi
  live_api=$(k -n "$NS" get deploy phoenix-api -o jsonpath="$ref_fields" 2>/dev/null)
  if [ "$live_api" != "$ref_api" ]; then
    say_fail "Deployment phoenix-api's image or command was changed; only its CPU request should change"
  fi
  if [ "$api_req_cpu" != "50m" ]; then
    say_fail "Deployment phoenix-api container 'api' must have resources.requests.cpu set to 50m (now: ${api_req_cpu:-unset})"
  fi
fi

# 3. HorizontalPodAutoscaler phoenix-api-hpa: edited in place, exact target
#    bounds, ScalingActive=True, and live currentMetrics populated.
other_hpas=$(k -n "$NS" get hpa -o name 2>/dev/null | grep -v '/phoenix-api-hpa$' | tr '\n' ' ')
if [ -n "$other_hpas" ]; then
  say_fail "unexpected extra HorizontalPodAutoscaler objects in $NS (${other_hpas% }); edit phoenix-api-hpa in place"
fi

hpa_line=$(k -n "$NS" get hpa phoenix-api-hpa -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.scaleTargetRef.kind}/{.spec.scaleTargetRef.name}{"|"}{.spec.minReplicas}{"|"}{.spec.maxReplicas}{"|"}{.status.conditions[?(@.type=="ScalingActive")].status}{"|"}{.status.conditions[?(@.type=="ScalingActive")].reason}{"|"}{.status.currentReplicas}{"|"}{.status.currentMetrics[*].resource.current.averageUtilization}' 2>/dev/null)
IFS='|' read -r hpa_nonce hpa_target hpa_min hpa_max hpa_active hpa_reason hpa_cur hpa_util <<EOT
$hpa_line
EOT

if [ "$hpa_nonce" != "$SEV_NONCE" ]; then
  say_fail "HorizontalPodAutoscaler phoenix-api-hpa in $NS is missing or was recreated; edit it in place"
else
  if [ "$hpa_target" != "Deployment/phoenix-api" ]; then
    say_fail "phoenix-api-hpa scaleTargetRef was changed (now: ${hpa_target:-unset}); it must target Deployment/phoenix-api"
  fi
  if [ "$hpa_min" != "1" ]; then
    say_fail "phoenix-api-hpa minReplicas must stay 1 (now: ${hpa_min:-unset})"
  fi
  if [ "$hpa_max" != "4" ]; then
    say_fail "phoenix-api-hpa maxReplicas must be 4 (now: ${hpa_max:-unset})"
  fi

  metrics_spec=$(k -n "$NS" get hpa phoenix-api-hpa -o jsonpath='{range .spec.metrics[*]}{.type}|{.resource.name}|{.resource.target.type}|{.resource.target.averageUtilization}{"\n"}{end}' 2>/dev/null)
  if [ "$metrics_spec" != "Resource|cpu|Utilization|50" ]; then
    say_fail "phoenix-api-hpa must keep a single CPU Utilization metric with averageUtilization 50 (now: ${metrics_spec:-none})"
  fi

  if [ "$hpa_active" != "True" ]; then
    say_fail "phoenix-api-hpa ScalingActive is ${hpa_active:-unset} (${hpa_reason:-unknown}); HPA must be actively reading CPU metrics (manual scaling while HPA is broken does not count)"
  fi

  case "$hpa_util" in
    ''|*[!0-9]*)
      say_fail "phoenix-api-hpa status.currentMetrics has no live CPU averageUtilization yet (now: ${hpa_util:-empty}); wait for the HPA sync loop after fixing requests.cpu"
      ;;
  esac
fi

# 4. Live scale-up verified: HPA currentReplicas >= 2 and >= 2 Ready pods
#    running with the 50m CPU request.
case "${hpa_cur:-}" in
  ''|*[!0-9]*) hpa_cur_num=0 ;;
  *) hpa_cur_num=$hpa_cur ;;
esac
if [ "$hpa_cur_num" -lt 2 ]; then
  say_fail "phoenix-api-hpa currentReplicas is ${hpa_cur:-0}; expected autoscaling to at least 2 replicas (wait ~15-30s after applying the fix for HPA to scale up)"
fi

if [ "${api_ready:-0}" -lt 2 ] || [ "${api_avail:-0}" -lt 2 ]; then
  say_fail "Deployment phoenix-api has ${api_ready:-0} Ready and ${api_avail:-0} Available replicas; expected at least 2 Ready replicas"
else
  pods=$(k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.metadata.name}|{.metadata.deletionTimestamp}|{.status.phase}|{.status.containerStatuses[*].ready}|{.spec.containers[*].resources.requests.cpu}|{.metadata.ownerReferences[?(@.controller==true)].kind}{"\n"}{end}' 2>/dev/null)
  good_pods=0
  while IFS='|' read -r pname pdel pphase pready pcpu powner; do
    [ -n "$pname" ] || continue
    if [ -z "$pdel" ] && [ "$pphase" = "Running" ] && [ "$pready" = "true" ] && [ "$pcpu" = "50m" ] && [ "$powner" = "ReplicaSet" ]; then
      good_pods=$(( good_pods + 1 ))
    fi
  done <<EOT
$pods
EOT
  if [ "$good_pods" -lt 2 ]; then
    say_fail "only $good_pods Ready phoenix-api pods are running with requests.cpu=50m owned by a ReplicaSet; wait for the rollout and HPA scale-up to complete"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-api has requests.cpu=50m, phoenix-api-hpa is ScalingActive=True with live CPU metrics (${hpa_util}%), and phoenix-api scaled to ${hpa_cur} Ready replicas"

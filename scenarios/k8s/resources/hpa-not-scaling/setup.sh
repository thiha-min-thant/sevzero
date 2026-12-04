#!/usr/bin/env bash
# Plants the incident for k8s/resources/hpa-not-scaling: metrics-server serving
# live cluster metrics, phoenix-api under steady CPU load from wren-load but
# omitting resources.requests.cpu, and HorizontalPodAutoscaler phoenix-api-hpa
# capped at maxReplicas 1. Waits for the SYMPTOM: live CPU metrics on
# phoenix-api and HPA condition ScalingActive=False (FailedGetResourceMetric).
# Runs on the host with kubectl only, written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
DEADLINE=$(( $(date +%s) + 270 ))
budget() {
  local want=$1 left
  left=$(( DEADLINE - $(date +%s) ))
  if [ "$left" -lt 1 ]; then left=1; fi
  if [ "$left" -lt "$want" ]; then echo "$left"; else echo "$want"; fi
}
k() { kubectl --request-timeout=60s "$@"; }
mark() { echo "setup: +$SECONDS""s $*"; }
die() {
  echo "setup: $*" >&2
  kubectl --request-timeout=10s -n "$NS" get all,hpa >&2 || true
  kubectl --request-timeout=10s -n "$NS" describe hpa phoenix-api-hpa >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}

ADDON="$SEV_SCENARIO_DIR/../../_addons/metrics-server"
[ -f "$ADDON/install.sh" ] || die "the metrics-server add-on is not at $ADDON; this scenario needs scenarios/k8s/_addons beside its topic directory"
# shellcheck source=/dev/null
. "$ADDON/install.sh"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/10-phoenix-api.yaml >/dev/null || die "could not apply Deployment phoenix-api"
k apply -f manifests/20-phoenix-service.yaml >/dev/null || die "could not apply Service phoenix-api"
k apply -f manifests/30-wren-load.yaml >/dev/null || die "could not apply Deployment wren-load"

install_metrics_server "$ADDON"

kubectl -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget 120)s" >/dev/null || die "phoenix-api did not roll out"
kubectl -n "$NS" rollout status deploy/wren-load --timeout="$(budget 120)s" >/dev/null || die "wren-load did not roll out"
k apply -f manifests/40-phoenix-hpa.yaml >/dev/null || die "could not apply HorizontalPodAutoscaler phoenix-api-hpa"

# Tag every object once with the session nonce. Annotating wren-load moves its
# metadata.generation to 2.
k -n "$NS" annotate deploy phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag phoenix-api"
k -n "$NS" annotate deploy wren-load "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag wren-load"
k -n "$NS" annotate svc phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag Service phoenix-api"
k -n "$NS" annotate hpa phoenix-api-hpa "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag phoenix-api-hpa"

wren_gen=$(k -n "$NS" get deploy wren-load -o jsonpath='{.metadata.generation}')
[ "$wren_gen" = "2" ] || die "expected wren-load generation 2 after tagging, got ${wren_gen:-unset}"
mark "workloads and HPA deployed; waiting for steady CPU load and FailedGetResourceMetric"

hpa_broken=0
cpu_seen=0
for _ in $(seq 1 30); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  cond=$(k -n "$NS" get hpa phoenix-api-hpa -o jsonpath='{.status.conditions[?(@.type=="ScalingActive")].status}|{.status.conditions[?(@.type=="ScalingActive")].reason}' 2>/dev/null || true)
  if [ "$cond" = "False|FailedGetResourceMetric" ]; then
    hpa_broken=1
  fi
  top_line=$(k -n "$NS" top pods -l app=phoenix-api --no-headers 2>/dev/null || true)
  cpu_m=$(printf '%s\n' "$top_line" | awk 'NR==1 { gsub(/m$/, "", $2); print $2 }')
  case "$cpu_m" in
    ''|*[!0-9]*) ;;
    *)
      if [ "$cpu_m" -ge 40 ]; then
        cpu_seen=1
      fi
      ;;
  esac
  if [ "$hpa_broken" -eq 1 ] && [ "$cpu_seen" -eq 1 ]; then
    mark "symptom confirmed: phoenix-api using ${cpu_m}m CPU and HPA reports ScalingActive=False (FailedGetResourceMetric)"
    exit 0
  fi
  sleep 3
done

die "symptom did not appear in time (hpa_broken=$hpa_broken, cpu_seen=$cpu_seen, top=${top_line:-none})"

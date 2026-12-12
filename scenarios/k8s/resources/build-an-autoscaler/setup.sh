#!/usr/bin/env bash
# Baseline setup for k8s/resources/build-an-autoscaler: installs metrics-server,
# deploys phoenix-reporter (1 replica, 50m CPU request) and wren-soak driving
# steady CPU load, and records salted UID hashes on Namespace/ledger.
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
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | cut -c1-16
  else
    printf '%s' "$1" | shasum -a 256 | cut -c1-16
  fi
}
die() {
  echo "setup: $*" >&2
  kubectl --request-timeout=10s -n "$NS" get all,hpa >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}

ADDON="$SEV_SCENARIO_DIR/../../_addons/metrics-server"
[ -f "$ADDON/install.sh" ] || die "metrics-server add-on not found at $ADDON"
# shellcheck source=/dev/null
. "$ADDON/install.sh"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/10-phoenix-reporter.yaml >/dev/null || die "could not apply phoenix-reporter"
k apply -f manifests/20-phoenix-service.yaml >/dev/null || die "could not apply Service phoenix-reporter"
k apply -f manifests/30-wren-soak.yaml >/dev/null || die "could not apply wren-soak"

install_metrics_server "$ADDON"

kubectl -n "$NS" rollout status deploy/phoenix-reporter --timeout="$(budget 120)s" >/dev/null || die "phoenix-reporter did not roll out"
kubectl -n "$NS" rollout status deploy/wren-soak --timeout="$(budget 120)s" >/dev/null || die "wren-soak did not roll out"

rep_uid=$(k -n "$NS" get deploy phoenix-reporter -o jsonpath='{.metadata.uid}')
svc_uid=$(k -n "$NS" get svc phoenix-reporter -o jsonpath='{.metadata.uid}')
soak_uid=$(k -n "$NS" get deploy wren-soak -o jsonpath='{.metadata.uid}')
k annotate namespace "$NS" \
  "ledger.internal/reporter-hash=$(sha256_of "${rep_uid}:${SEV_NONCE}")" \
  "ledger.internal/service-hash=$(sha256_of "${svc_uid}:${SEV_NONCE}")" \
  "ledger.internal/soak-hash=$(sha256_of "${soak_uid}:${SEV_NONCE}")" \
  --overwrite >/dev/null || die "could not record salted UID hashes"

# Wait for metrics-server to report live CPU usage on phoenix-reporter.
for _ in $(seq 1 30); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  top_line=$(k -n "$NS" top pods -l app=phoenix-reporter --no-headers 2>/dev/null || true)
  cpu_m=$(printf '%s\n' "$top_line" | awk 'NR==1 { gsub(/m$/, "", $2); print $2 }')
  case "$cpu_m" in
    ''|*[!0-9]*) ;;
    *)
      if [ "$cpu_m" -ge 30 ]; then
        mark "baseline ready: phoenix-reporter at ${cpu_m}m CPU under wren-soak load"
        exit 0
      fi
      ;;
  esac
  sleep 3
done

die "live CPU metrics did not appear on phoenix-reporter in time (top=${top_line:-none})"

#!/usr/bin/env bash
# Prepares the starting state for k8s/observability/trace-through-the-edge:
# phoenix-api behind Gateway phoenix-edge and HTTPRoute phoenix-api in ledger,
# OpenTelemetry Collector wren-otel listening on OTLP/gRPC 4317 in wren, and
# phoenix-web sending untraced and traced /header?key=Traceparent probes every
# three seconds. Nothing is broken; tracing is simply not enabled yet. Runs on
# the host with kubectl only, written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
OTEL_NS=wren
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
  kubectl --request-timeout=10s -n "$NS" get all,gateway,httproute >&2 || true
  kubectl --request-timeout=10s -n "$OTEL_NS" get all >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}
# wait_log DEPLOY PATTERN TRIES: true once one of the client's last two log
# lines matches, checked every 3 s and never past the deadline.
wait_log() {
  local deploy=$1 pattern=$2 tries=$3 i=0
  while [ "$i" -lt "$tries" ]; do
    if [ "$(date +%s)" -ge "$DEADLINE" ]; then return 1; fi
    if k -n "$NS" logs "deploy/$deploy" --tail=2 2>/dev/null | grep -E "$pattern" >/dev/null; then return 0; fi
    sleep 3
    i=$(( i + 1 ))
  done
  return 1
}

ADDON="$SEV_SCENARIO_DIR/../../_addons/gateway-api"
[ -f "$ADDON/install.sh" ] || die "the Gateway API add-on is not at $ADDON; this scenario needs scenarios/k8s/_addons beside its topic directory"
# shellcheck source=/dev/null
. "$ADDON/install.sh"

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create the namespaces"
k apply -f manifests/10-phoenix-api.yaml -f manifests/15-wren-otel.yaml \
  -f manifests/20-phoenix-web.yaml >/dev/null \
  || die "could not apply the workloads"

# The nonce on Deployments lets check.sh tell the deployed objects from
# recreated look-alikes; this is their only update, so metadata.generation is 2.
k -n "$NS" annotate deploy phoenix-api phoenix-web \
  "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Deployments in $NS"
k -n "$OTEL_NS" annotate deploy wren-otel \
  "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Deployment wren-otel"
k -n "$NS" annotate svc phoenix-api \
  "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Service phoenix-api"
k -n "$OTEL_NS" annotate svc wren-otel \
  "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Service wren-otel"
k -n "$OTEL_NS" annotate cm wren-otel-config \
  "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag ConfigMap wren-otel-config"

install_gateway_api "$ADDON"
kubectl wait --for=condition=Established --timeout="$(budget 60)s" \
  crd/observabilitypolicies.gateway.nginx.org >/dev/null \
  || die "CRD observabilitypolicies.gateway.nginx.org was not established"

# NginxProxy nginx-gateway-proxy-config is edited in place by the trainee, so
# only its identity (nonce) and kubernetes settings are graded.
k -n nginx-gateway annotate nginxproxies nginx-gateway-proxy-config \
  "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag NginxProxy nginx-gateway-proxy-config"

k apply -f manifests/30-gateway.yaml >/dev/null || die "could not create the Gateway and HTTPRoute"
# Neither the Gateway nor the HTTPRoute is to be edited: nonce and generation 1
# (annotations do not move a custom resource's generation).
k -n "$NS" annotate gateway phoenix-edge "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Gateway phoenix-edge"
k -n "$NS" annotate httproute phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag HTTPRoute phoenix-api"

for d in phoenix-api phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done
kubectl -n "$OTEL_NS" rollout status deploy/wren-otel --timeout="$(budget 120)s" >/dev/null || die "wren-otel did not roll out"
kubectl -n "$NS" wait --for=condition=Programmed gateway/phoenix-edge --timeout="$(budget 120)s" >/dev/null \
  || die "the controller did not program Gateway phoenix-edge"

# Baseline: fresh requests carry no traceparent, traced requests pass through
# unchanged, and wren-otel has received no spans.
wait_log phoenix-web 'fresh=none in=[0-9a-f]{32}/[0-9a-f]{16} prop=00-[0-9a-f]{32}-[0-9a-f]{16}-01$' 40 \
  || die "phoenix-web does not see the baseline edge responses: $(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)"
spans=$(k -n "$OTEL_NS" logs deploy/wren-otel 2>/dev/null | grep -c 'Trace ID' || true)
[ "${spans:-0}" -eq 0 ] || die "wren-otel already received $spans span(s) before tracing was configured"
mark "edge serves phoenix-api without tracing; wren-otel is ready on 4317 with zero spans"

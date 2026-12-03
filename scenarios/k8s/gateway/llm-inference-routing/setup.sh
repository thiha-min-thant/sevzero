#!/usr/bin/env bash
# Prepares the starting state for k8s/gateway/llm-inference-routing: installs
# Gateway API + NGINX Gateway Fabric via the shared add-on, enables the
# Gateway API Inference Extension (InferencePool v1) on the controller, deploys
# phoenix-llm-fast (2 replicas, already exposed via InferencePool and
# HTTPRoute) and phoenix-llm-large (1 replica, unexposed), stages both Endpoint
# Picker Services, and verifies phoenix-web reaches phoenix-llm-fast on all
# probes with no rate limiting yet. Runs on the host with kubectl only,
# written for bash 3.2.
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
  kubectl --request-timeout=10s -n "$NS" get all,gateway,httproute,inferencepool,ratelimitpolicy >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  kubectl --request-timeout=10s -n nginx-gateway logs deploy/nginx-gateway --tail=15 >&2 || true
  exit 1
}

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

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k apply -f manifests/10-phoenix-llm-fast.yaml -f manifests/15-phoenix-llm-large.yaml \
  -f manifests/20-phoenix-web.yaml >/dev/null || die "could not apply the workloads"
k -n "$NS" annotate deploy phoenix-llm-fast phoenix-llm-large phoenix-web \
  "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the Deployments"

install_gateway_api "$ADDON"

# Enable Gateway API Inference Extension (inference.networking.k8s.io/v1) on
# NGINX Gateway Fabric without modifying the shared add-on.
k apply --server-side --force-conflicts -f manifests/05-inferencepool-crd.yaml >/dev/null \
  || die "could not apply the InferencePool CRD"
kubectl wait --for=condition=Established crd/inferencepools.inference.networking.k8s.io \
  --timeout="$(budget 60)s" >/dev/null || die "the InferencePool CRD was not established"
k annotate crd inferencepools.inference.networking.k8s.io \
  "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the InferencePool CRD"

k patch clusterrole nginx-gateway --type=json -p '[
  {"op":"add","path":"/rules/-","value":{"apiGroups":["inference.networking.k8s.io"],"resources":["inferencepools"],"verbs":["get","list","watch"]}},
  {"op":"add","path":"/rules/-","value":{"apiGroups":["inference.networking.k8s.io"],"resources":["inferencepools/status","inferencepools/finalizers"],"verbs":["update"]}}
]' >/dev/null || die "could not add InferencePool RBAC rules to ClusterRole nginx-gateway"

k -n nginx-gateway patch deploy nginx-gateway --type=json -p '[
  {"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--gateway-api-inference-extension"},
  {"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--endpoint-picker-disable-tls"}
]' >/dev/null || die "could not enable --gateway-api-inference-extension on nginx-gateway"

kubectl -n nginx-gateway rollout status deploy/nginx-gateway --timeout="$(budget 120)s" >/dev/null \
  || die "nginx-gateway did not roll out with the Inference Extension enabled"
mark "Inference Extension enabled on nginx-gateway"

# Apply Gateway, baseline InferencePool phoenix-llm-fast, and HTTPRoute phoenix-llm-fast.
made=0
for _ in $(seq 1 15); do
  if k apply -f manifests/30-gateway.yaml >/dev/null 2>&1; then
    made=1
    break
  fi
  sleep 2
done
[ "$made" -eq 1 ] || die "could not apply Gateway, InferencePool, and HTTPRoute: $(k apply -f manifests/30-gateway.yaml 2>&1 || true)"

k -n "$NS" annotate gateway phoenix-edge "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Gateway phoenix-edge"
k -n "$NS" annotate inferencepools phoenix-llm-fast "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag InferencePool phoenix-llm-fast"
k -n "$NS" annotate httproute phoenix-llm-fast "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag HTTPRoute phoenix-llm-fast"

for d in phoenix-llm-fast phoenix-llm-large phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done
kubectl -n "$NS" wait --for=condition=Programmed gateway/phoenix-edge --timeout="$(budget 120)s" >/dev/null \
  || die "the controller did not program Gateway phoenix-edge"

wait_log phoenix-web 'fast=ok\(phoenix-llm-fast-[a-z0-9-]+\) fast_burst=ok:4,429:0,err:0 other=fail\(404\) large=fail\(404\) large_burst=ok:0,429:0,err:4$' 40 \
  || die "phoenix-web does not see the expected starting state: $(k -n "$NS" logs deploy/phoenix-web --tail=2 2>/dev/null || true)"
mark "starting state verified: /v1/chat reaches InferencePool phoenix-llm-fast and /v1/reasoning is not routed yet"

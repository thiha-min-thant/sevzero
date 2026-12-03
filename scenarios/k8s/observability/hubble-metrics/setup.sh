#!/usr/bin/env bash
# Prepares the starting state for k8s/observability/hubble-metrics: a
# single-node kind cluster on Cilium with Hubble enabled (Prometheus metrics
# server disabled), workloads in ledger generating DNS, HTTP, TCP, and dropped
# flows, and wren-scraper in wren polling http://<node-ip>:9965/metrics.
# Runs on the host with kubectl only, written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
WREN=wren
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
  kubectl --request-timeout=10s -n "$NS" get all >&2 || true
  kubectl --request-timeout=10s -n "$WREN" get all >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}
wait_log() {
  local ns=$1 deploy=$2 pattern=$3 tries=$4 i=0
  while [ "$i" -lt "$tries" ]; do
    if [ "$(date +%s)" -ge "$DEADLINE" ]; then return 1; fi
    if k -n "$ns" logs "deploy/$deploy" --tail=2 2>/dev/null | grep -E "$pattern" >/dev/null; then return 0; fi
    sleep 3
    i=$(( i + 1 ))
  done
  return 1
}

ADDON="$SEV_SCENARIO_DIR/../../_addons/cilium"
[ -f "$ADDON/install.sh" ] || die "the Cilium add-on is not at $ADDON; this scenario needs scenarios/k8s/_addons beside its topic directory"
# shellcheck source=/dev/null
. "$ADDON/install.sh"

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create the namespaces"
k apply -f manifests/10-phoenix-api.yaml -f manifests/20-phoenix-web.yaml -f manifests/40-wren-scraper.yaml >/dev/null \
  || die "could not apply the workloads"
# One annotation update per Deployment so metadata.generation is 2.
k -n "$NS" annotate deploy phoenix-api phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag ledger Deployments"
k -n "$WREN" annotate deploy wren-scraper "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag wren-scraper"

install_cilium "$ADDON"

k apply -f manifests/30-api-ingress.yaml -f manifests/31-web-dns-visibility.yaml >/dev/null \
  || die "could not apply the CiliumNetworkPolicies"
# Annotating a custom resource leaves its metadata.generation at 1.
k -n "$NS" annotate ciliumnetworkpolicy api-ingress web-dns-visibility "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the CiliumNetworkPolicies"

for d in phoenix-api phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done
kubectl -n "$WREN" rollout status deploy/wren-scraper --timeout="$(budget 120)s" >/dev/null || die "wren-scraper did not roll out"

wait_log "$NS" phoenix-web 'api=200 legacy=000' 30 || cilium_die "phoenix-web is not seeing 200 on 8080 and 000 on 9090"
wait_log "$WREN" wren-scraper 'metrics=000' 20 || cilium_die "wren-scraper is not reporting metrics=000 while Hubble metrics are disabled"

seen_drop=0
seen_dns=0
for _ in $(seq 1 25); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if [ "$seen_drop" -eq 0 ] && hubble observe --verdict DROPPED --to-port 9090 --last 5 2>/dev/null | grep 9090 >/dev/null; then
    seen_drop=1
  fi
  if [ "$seen_dns" -eq 0 ] && hubble observe --protocol dns --from-namespace "$NS" --last 5 2>/dev/null | grep -i 'phoenix-api' >/dev/null; then
    seen_dns=1
  fi
  if [ "$seen_drop" -eq 1 ] && [ "$seen_dns" -eq 1 ]; then
    mark "Hubble observes DNS and dropped traffic in ledger; Prometheus metrics server on :9965 is off"
    exit 0
  fi
  sleep 3
done
hubble observe --from-namespace "$NS" --last 10 >&2 || true
cilium_die "Hubble did not observe expected ledger DNS and dropped flows (drop=$seen_drop dns=$seen_dns)"

#!/usr/bin/env bash
# Prepares the starting state for k8s/networking/wireguard-between-nodes: a
# three-node kind cluster running Cilium with transparent encryption disabled,
# phoenix-web on the first worker and phoenix-api on the second worker, with
# cross-node traffic succeeding in the clear. Host script: bash 3.2, kubectl
# only.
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
  kubectl --request-timeout=10s get nodes -o wide >&2 || true
  kubectl --request-timeout=10s -n "$NS" get all -o wide >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}
sha256_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | sha256sum)
  else
    digest=$(printf '%s' "$1" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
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

ADDON="$SEV_SCENARIO_DIR/../../_addons/cilium"
[ -f "$ADDON/install.sh" ] || die "the Cilium add-on is not at $ADDON; this scenario needs scenarios/k8s/_addons beside its topic directory"
# shellcheck source=/dev/null
. "$ADDON/install.sh"

# Wait for the control plane and both worker nodes to register before
# installing Cilium so install_cilium brings up all three nodes together.
WORKERS=""
CP_NODE=""
for _ in $(seq 1 30); do
  CP_NODE=$(k get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
  WORKERS=$(k get nodes -l '!node-role.kubernetes.io/control-plane' --sort-by=.metadata.name -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
  if [ -n "$CP_NODE" ] && [ "$(printf '%s\n' "$WORKERS" | grep -c . || true)" = "2" ]; then break; fi
  sleep 2
done
[ -n "$CP_NODE" ] || die "expected one control-plane node, found none"
[ "$(printf '%s\n' "$WORKERS" | grep -c . || true)" = "2" ] || die "expected two worker nodes, found: $WORKERS"
WORKER1=$(printf '%s\n' "$WORKERS" | sed -n '1p')
WORKER2=$(printf '%s\n' "$WORKERS" | sed -n '2p')

install_cilium "$ADDON"

enc=$(k -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg encrypt status 2>/dev/null || true)
case "$enc" in
  *"Encryption: Disabled"*) ;;
  *) cilium_die "expected Cilium encryption to start Disabled, got: ${enc:-empty}" ;;
esac

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
sed -e "s/__WORKER2__/$WORKER2/g" manifests/10-phoenix-api.yaml | k apply -f - >/dev/null \
  || die "could not apply phoenix-api"
sed -e "s/__WORKER1__/$WORKER1/g" manifests/20-phoenix-web.yaml | k apply -f - >/dev/null \
  || die "could not apply phoenix-web"

# Tag the Deployments once (generation becomes 2), the Service, and record
# non-forgeable hashes of the three nodes' roles on the namespace.
k -n "$NS" annotate deploy phoenix-api phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"
k -n "$NS" annotate svc phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Service phoenix-api"
k annotate namespace "$NS" \
  "ledger.internal/instance=$SEV_NONCE" \
  "ledger.internal/cp-node=$(sha256_of "$SEV_NONCE:$CP_NODE")" \
  "ledger.internal/web-node=$(sha256_of "$SEV_NONCE:$WORKER1")" \
  "ledger.internal/api-node=$(sha256_of "$SEV_NONCE:$WORKER2")" \
  --overwrite >/dev/null || die "could not tag namespace $NS"

for d in phoenix-api phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done

wait_log phoenix-web 'api=ok\(phoenix-api-' 30 || cilium_die "phoenix-web on $WORKER1 cannot reach phoenix-api on $WORKER2 at start"
mark "workloads ready (phoenix-web on $WORKER1 -> phoenix-api on $WORKER2); Cilium encryption is Disabled"

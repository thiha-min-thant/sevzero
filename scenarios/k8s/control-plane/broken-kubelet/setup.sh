#!/usr/bin/env bash
# Sets up k8s/control-plane/broken-kubelet: deploys phoenix-api onto the
# worker node, records a salted digest of the worker's healthy kubelet
# drop-in, then breaks --config in 10-kubeadm.conf and restarts kubelet so
# the worker transitions to NotReady.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_CLUSTER:?SEV_CLUSTER must be set}"

NS=ledger
WORKER="${SEV_CLUSTER}-worker"
UNIT_DROPIN="/etc/systemd/system/kubelet.service.d/10-kubeadm.conf"

k() { kubectl --request-timeout=20s "$@"; }
die() { echo "setup: $*" >&2; exit 1; }
sha256_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | sha256sum)
  else
    digest=$(printf '%s' "$1" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}

deadline=$(($(date +%s) + 240))
budget() {
  local left=$((deadline - $(date +%s)))
  if [ "$left" -le 0 ]; then
    die "timed out waiting for setup"
  fi
  printf '%s' "$left"
}

# 1. Wait for both nodes to be Ready.
k wait --for=condition=Ready node --all --timeout="$(budget)s" >/dev/null

# 2. Deploy ledger/phoenix-api onto the worker node and verify it is Ready.
k apply -f manifests/00-namespace.yaml >/dev/null
k apply -f manifests/10-phoenix-api.yaml >/dev/null
k -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget)s" >/dev/null

# Confirm both pods landed on the worker node.
placed=$(k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | grep -c "^${WORKER}$" || true)
if [ "$placed" -ne 2 ]; then
  die "expected 2 phoenix-api pods on $WORKER, found $placed"
fi

# 3. Record salted digest of the original kubelet drop-in and mark collateral.
orig_unit=$(docker exec "$WORKER" cat "$UNIT_DROPIN" </dev/null)
case "$orig_unit" in
  *'--config=/var/lib/kubelet/config.yaml'*) ;;
  *) die "unexpected kubelet drop-in in $WORKER: missing --config=/var/lib/kubelet/config.yaml" ;;
esac
unit_seal=$(sha256_of "$SEV_NONCE:$orig_unit")

k annotate namespace "$NS" \
  "ledger.internal/instance=$SEV_NONCE" \
  "ledger.internal/kubelet-unit=$unit_seal" --overwrite >/dev/null
k -n "$NS" annotate deploy phoenix-api \
  "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null

# 4. Break kubelet's --config path on the worker node and restart kubelet.
docker exec "$WORKER" sed -i 's|--config=/var/lib/kubelet/config\.yaml|--config=/var/lib/kubelet/config.yml|g' "$UNIT_DROPIN" </dev/null
docker exec "$WORKER" systemctl daemon-reload </dev/null
docker exec "$WORKER" systemctl restart kubelet </dev/null || true

# 5. Wait for the symptom: kubelet inactive on the worker and Node NotReady.
while [ "$(date +%s)" -lt "$deadline" ]; do
  state=$(docker exec "$WORKER" systemctl is-active kubelet </dev/null 2>/dev/null || true)
  ready=$(k get node "$WORKER" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  if [ "$state" != "active" ] && [ "$ready" != "True" ]; then
    exit 0
  fi
  sleep 3
done

die "worker $WORKER did not transition to NotReady (state=${state:-unset}, ready=${ready:-unset})"

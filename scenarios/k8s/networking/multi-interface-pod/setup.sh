#!/usr/bin/env bash
# Prepares the starting state for k8s/networking/multi-interface-pod: installs
# Multus thin CNI on top of kindnet, attaches phoenix-api to storage-peer
# (net1 = 192.168.50.10/24), and deploys phoenix-web with only primary eth0.
# Nothing is broken; the trainee creates NetworkAttachmentDefinition
# ledger-storage-net and attaches it to phoenix-web. Runs on the host with
# kubectl only, written for bash 3.2.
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
  kubectl --request-timeout=10s -n kube-system get pods -l app=multus -o wide >&2 || true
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

kubectl wait --for=condition=Ready nodes --all --timeout="$(budget 60)s" >/dev/null \
  || die "node did not become Ready"

# Install Multus thin CNI on top of kindnet and wait until 00-multus.conf has
# been generated on the node before creating workloads that expect net1.
k apply -f manifests/multus/00-multus.yaml >/dev/null || die "could not apply Multus manifest"
kubectl wait --for=condition=Established crd/network-attachment-definitions.k8s.cni.cncf.io --timeout="$(budget 60)s" >/dev/null \
  || die "NetworkAttachmentDefinition CRD did not become Established"
kubectl -n kube-system rollout status ds/kube-multus-ds --timeout="$(budget 150)s" >/dev/null \
  || die "kube-multus-ds did not roll out"

multus_ready=0
for _ in $(seq 1 30); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if k -n kube-system logs ds/kube-multus-ds -c kube-multus 2>/dev/null | grep 'multus config file is created' >/dev/null; then
    multus_ready=1
    break
  fi
  sleep 2
done
[ "$multus_ready" -eq 1 ] || die "Multus did not finish generating 00-multus.conf"
mark "Multus thin CNI installed and 00-multus.conf created"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/05-storage-peer-nad.yaml >/dev/null || die "could not create storage-peer NAD"
k apply -f manifests/10-phoenix-api.yaml >/dev/null || die "could not apply phoenix-api"
k apply -f manifests/20-phoenix-web.yaml >/dev/null || die "could not apply phoenix-web"

# Record a non-forgeable hash of storage-peer's config on the namespace, and
# stamp storage-peer (generation stays 1) plus both Deployments (generation 2).
peer_cfg=$(k -n "$NS" get net-attach-def storage-peer -o jsonpath='{.spec.config}') || die "could not read storage-peer config"
k -n "$NS" annotate net-attach-def storage-peer "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag storage-peer"
k -n "$NS" annotate deploy phoenix-api phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Deployments"
k annotate namespace "$NS" "ledger.internal/instance=$SEV_NONCE" \
  "ledger.internal/storage-peer=$(sha256_of "$SEV_NONCE:$peer_cfg")" --overwrite >/dev/null \
  || die "could not tag namespace $NS"

kubectl -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget 120)s" >/dev/null \
  || die "phoenix-api did not roll out"
kubectl -n "$NS" rollout status deploy/phoenix-web --timeout="$(budget 120)s" >/dev/null \
  || die "phoenix-web did not roll out"

# Confirm phoenix-api received secondary interface net1 at 192.168.50.10/24.
api_pod=$(k -n "$NS" get pods -l app=phoenix-api --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')
[ -n "$api_pod" ] || die "could not find running phoenix-api pod"
api_net1=$(k -n "$NS" exec "$api_pod" -- ip -4 -o addr show dev net1 2>/dev/null) || die "phoenix-api has no net1 interface"
case "$api_net1" in
  *' 192.168.50.10/24 '*) ;;
  *) die "phoenix-api net1 does not have 192.168.50.10/24 (got: $api_net1)" ;;
esac

# Wait for the starting symptom: primary eth0 works, secondary net1 is absent.
started=0
for _ in $(seq 1 25); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if k -n "$NS" logs deploy/phoenix-web --tail=2 2>/dev/null | grep 'primary=ok storage=unreachable' >/dev/null; then
    started=1
    break
  fi
  sleep 2
done
[ "$started" -eq 1 ] || die "phoenix-web did not log primary=ok storage=unreachable at start"
mark "phoenix-api ready on net1=192.168.50.10/24; phoenix-web logs primary=ok storage=unreachable"

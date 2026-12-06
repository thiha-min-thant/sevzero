#!/usr/bin/env bash
# Sets up k8s/control-plane/ha-control-plane: waits for all 3 control-plane
# nodes and etcd quorum, deploys ledger/phoenix-api, records a salted digest
# of control-plane3's healthy kube-controller-manager flags, then breaks
# --kubeconfig in control-plane3's kube-controller-manager static pod manifest
# while keeping the HA control plane reachable.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_CLUSTER:?SEV_CLUSTER must be set}"

NS=ledger
CP1="${SEV_CLUSTER}-control-plane"
CP2="${SEV_CLUSTER}-control-plane2"
CP3="${SEV_CLUSTER}-control-plane3"
KCM3="kube-controller-manager-${CP3}"
MANIFEST="/etc/kubernetes/manifests/kube-controller-manager.yaml"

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

# 1. Wait for all 3 control-plane nodes and control-plane3's controller-manager to be Ready.
k wait --for=condition=Ready "node/$CP1" "node/$CP2" "node/$CP3" --timeout="$(budget)s" >/dev/null
k -n kube-system wait --for=condition=Ready "pod/$KCM3" --timeout="$(budget)s" >/dev/null

# 2. Deploy ledger/phoenix-api and verify it is Ready.
k apply -f manifests/00-namespace.yaml >/dev/null
k apply -f manifests/10-phoenix-api.yaml >/dev/null
k -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget)s" >/dev/null

# 3. Record salted digest of control-plane3's original kube-controller-manager
#    command and mark collateral.
orig_cmd=$(k -n kube-system get pod "$KCM3" -o jsonpath='{.spec.containers[0].command}')
case "$orig_cmd" in
  *'--kubeconfig=/etc/kubernetes/controller-manager.conf'*) ;;
  *) die "unexpected $KCM3 command: $orig_cmd" ;;
esac
cmd_seal=$(sha256_of "$SEV_NONCE:$orig_cmd")

k annotate namespace "$NS" \
  "ledger.internal/instance=$SEV_NONCE" \
  "ledger.internal/kcm3-cmd=$cmd_seal" --overwrite >/dev/null
k -n "$NS" annotate deploy phoenix-api \
  "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null

# 4. Break --kubeconfig in control-plane3's kube-controller-manager manifest atomically.
docker exec "$CP3" bash -c "sed 's|--kubeconfig=/etc/kubernetes/controller-manager\.conf|--kubeconfig=/etc/kubernetes/controller-manager.config|g' '$MANIFEST' > /etc/kubernetes/kube-controller-manager.yaml.tmp && mv /etc/kubernetes/kube-controller-manager.yaml.tmp '$MANIFEST'" </dev/null

# 5. Wait for the symptom: kube-controller-manager on control-plane3 becomes not Ready.
while [ "$(date +%s)" -lt "$deadline" ]; do
  line=$(k -n kube-system get pod "$KCM3" -o jsonpath='{.status.containerStatuses[0].ready}{"|"}{.spec.containers[0].command}' 2>/dev/null || true)
  case "$line" in
    'false|'*'--kubeconfig=/etc/kubernetes/controller-manager.config'*)
      exit 0
      ;;
  esac
  sleep 3
done

die "$KCM3 did not transition to failing state (last=${line:-unset})"

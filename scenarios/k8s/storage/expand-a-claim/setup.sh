#!/usr/bin/env bash
# Prepares the starting state for k8s/storage/expand-a-claim: installs the
# minimal single-node hostpath.csi.k8s.io CSI driver in kube-system, creates
# StorageClass ledger-csi (allowVolumeExpansion: false), binds 1Gi PVC
# phoenix-ledger-data mounted at /data by Deployment phoenix-writer, and seals
# a session-specific sequence marker into /data/ledger.seq.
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
  kubectl --request-timeout=10s -n kube-system get sts,pods -l app.kubernetes.io/name=csi-hostpathplugin >&2 || true
  kubectl --request-timeout=10s -n "$NS" get all,pvc >&2 || true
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

# 1. Deploy minimal single-node hostpath.csi.k8s.io CSI driver in kube-system.
k apply -f manifests/00-csi-hostpath.yaml >/dev/null || die "could not apply CSI hostpath driver"
kubectl -n kube-system rollout status sts/csi-hostpathplugin --timeout="$(budget 150)s" >/dev/null || die "csi-hostpathplugin StatefulSet did not become ready"

# Wait until kubelet registers hostpath.csi.k8s.io on the node's CSINode.
registered=0
for _ in $(seq 1 30); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  drivers=$(k get csinode -o jsonpath='{.items[*].spec.drivers[*].name}' 2>/dev/null || true)
  case " $drivers " in
    *' hostpath.csi.k8s.io '*) registered=1; break ;;
  esac
  sleep 2
done
[ "$registered" -eq 1 ] || die "hostpath.csi.k8s.io did not register on CSINode"
k annotate csidriver hostpath.csi.k8s.io "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag CSIDriver hostpath.csi.k8s.io"
k -n kube-system annotate sts csi-hostpathplugin "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag StatefulSet csi-hostpathplugin"
mark "hostpath.csi.k8s.io CSI driver is ready"

# 2. Create namespace, StorageClass ledger-csi, 1Gi PVC, and phoenix-writer.
k apply -f manifests/10-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/20-storageclass.yaml >/dev/null || die "could not create StorageClass ledger-csi"
k apply -f manifests/30-pvc.yaml >/dev/null || die "could not create PVC phoenix-ledger-data"
k apply -f manifests/40-phoenix-writer.yaml >/dev/null || die "could not apply Deployment phoenix-writer"

k annotate storageclass standard "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag StorageClass standard"
k annotate storageclass ledger-csi "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag StorageClass ledger-csi"
k -n "$NS" annotate pvc phoenix-ledger-data "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag PVC phoenix-ledger-data"
# Single annotation update sets deploy/phoenix-writer generation to 2.
k -n "$NS" annotate deploy phoenix-writer "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag Deployment phoenix-writer"

# Wait for PVC to bind at 1Gi and phoenix-writer to roll out.
bound=0
for _ in $(seq 1 30); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  line=$(k -n "$NS" get pvc phoenix-ledger-data -o jsonpath='{.status.phase}{"|"}{.status.capacity.storage}{"|"}{.spec.volumeName}' 2>/dev/null || true)
  case "$line" in
    'Bound|1Gi|'?*) bound=1; break ;;
  esac
  sleep 2
done
[ "$bound" -eq 1 ] || die "PVC phoenix-ledger-data did not bind at 1Gi (last seen: ${line:-none})"
kubectl -n "$NS" rollout status deploy/phoenix-writer --timeout="$(budget 90)s" >/dev/null || die "phoenix-writer did not roll out"
mark "PVC phoenix-ledger-data is bound at 1Gi and phoenix-writer is ready"

# 3. Write session-sealed marker into /data/ledger.seq and verify read-back.
pod=$(k -n "$NS" get pods -l app=phoenix-writer -o jsonpath='{.items[0].metadata.name}') || die "could not find phoenix-writer pod"
[ -n "$pod" ] || die "phoenix-writer pod name is empty"
seq_marker="seq-$(sha256_of "$SEV_NONCE:ledger-seq" | cut -c1-16)"
# shellcheck disable=SC2016
k -n "$NS" exec "$pod" -- /bin/sh -c 'printf "%s\n" "$1" > /data/ledger.seq' -- "$seq_marker" </dev/null || die "could not write /data/ledger.seq"
got_marker=$(k -n "$NS" exec "$pod" -- cat /data/ledger.seq </dev/null 2>/dev/null | tr -d '\r\n') || true
[ "$got_marker" = "$seq_marker" ] || die "could not verify /data/ledger.seq (got: ${got_marker:-empty})"

# 4. Record sealed identity hashes on namespace ledger.
sc_uid=$(k get storageclass ledger-csi -o jsonpath='{.metadata.uid}') || die "could not read StorageClass ledger-csi UID"
pvc_uid=$(k -n "$NS" get pvc phoenix-ledger-data -o jsonpath='{.metadata.uid}') || die "could not read PVC phoenix-ledger-data UID"
pv_name=$(k -n "$NS" get pvc phoenix-ledger-data -o jsonpath='{.spec.volumeName}') || die "could not read bound PV name"
[ -n "$sc_uid" ] && [ -n "$pvc_uid" ] && [ -n "$pv_name" ] || die "identity fields are incomplete"

k annotate namespace "$NS" \
  "ledger.internal/instance=$SEV_NONCE" \
  "ledger.internal/sc-uid=$(sha256_of "$SEV_NONCE:$sc_uid")" \
  "ledger.internal/pvc-uid=$(sha256_of "$SEV_NONCE:$pvc_uid")" \
  "ledger.internal/pv-name=$(sha256_of "$SEV_NONCE:$pv_name")" \
  --overwrite >/dev/null || die "could not mark namespace $NS"

mark "starting state ready: 1Gi claim bound on ledger-csi (allowVolumeExpansion: false), /data/ledger.seq sealed"

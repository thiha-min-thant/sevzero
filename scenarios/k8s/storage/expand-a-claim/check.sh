#!/usr/bin/env bash
# Grades k8s/storage/expand-a-claim. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - deleting and recreating PVC phoenix-ledger-data at 5Gi (UID/PV changes
#     and /data/ledger.seq is lost or forged)
#   - deleting and recreating StorageClass ledger-csi with allowVolumeExpansion
#     instead of editing it in place (UID/nonce changes)
#   - enabling allowVolumeExpansion on ledger-csi without expanding the PVC
#   - editing Deployment phoenix-writer (e.g. swapping to emptyDir or another
#     PVC) or scaling/deleting the CSI driver in kube-system
#   - altering StorageClass standard or marking ledger-csi as the default class
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
NS=ledger
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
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
rolled_out() {
  kubectl -n "$2" rollout status "deploy/$1" --timeout=45s >/dev/null 2>&1 || return 1
  local line want updated available total
  line=$(k -n "$2" get deploy "$1" -o jsonpath='{.spec.replicas}{"|"}{.status.updatedReplicas}{"|"}{.status.availableReplicas}{"|"}{.status.replicas}' 2>/dev/null)
  IFS='|' read -r want updated available total <<EOT
$line
EOT
  [ -n "$want" ] && [ "$updated" = "$want" ] && [ "$available" = "$want" ] && [ "$total" = "$want" ]
}
live_pod() {
  local pods
  pods=$(k -n "$NS" get pods -l "app=$1" -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep '^|' | cut -d'|' -f2)
  if [ "$(printf '%s\n' "$pods" | grep -c .)" -eq 1 ]; then
    printf '%s' "$pods"
  fi
}

# 1. Collateral: namespace ledger, CSI driver, StorageClass standard, and
#    Deployment phoenix-writer are intact.
marks=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/sc-uid}{"|"}{.metadata.annotations.ledger\.internal/pvc-uid}{"|"}{.metadata.annotations.ledger\.internal/pv-name}' 2>/dev/null)
IFS='|' read -r ns_nonce want_sc_uid want_pvc_uid want_pv_name <<EOT
$marks
EOT
if [ "$ns_nonce" != "$SEV_NONCE" ] || [ -z "$want_sc_uid" ] || [ -z "$want_pvc_uid" ] || [ -z "$want_pv_name" ]; then
  say_fail "namespace $NS is not the one that was there (recreated or missing)"
fi

drv_nonce=$(k get csidriver hostpath.csi.k8s.io -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
if [ "$drv_nonce" != "$SEV_NONCE" ]; then
  say_fail "CSIDriver hostpath.csi.k8s.io was removed or replaced; leave the CSI driver untouched"
fi

sts_line=$(k -n kube-system get sts csi-hostpathplugin -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}{.status.readyReplicas}' 2>/dev/null)
IFS='|' read -r sts_nonce sts_rep sts_ready <<EOT
$sts_line
EOT
if [ "$sts_nonce" != "$SEV_NONCE" ] || [ "$sts_rep" != "1" ] || [ "$sts_ready" != "1" ]; then
  say_fail "StatefulSet csi-hostpathplugin in kube-system is not intact and ready (replicas=${sts_rep:-0}, ready=${sts_ready:-0}); leave the CSI driver untouched"
fi

std_line=$(k get storageclass standard -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.provisioner}{"|"}{.reclaimPolicy}{"|"}{.volumeBindingMode}{"|"}{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}' 2>/dev/null)
if [ "$std_line" != "$SEV_NONCE|rancher.io/local-path|Delete|WaitForFirstConsumer|true" ]; then
  say_fail "StorageClass standard was changed or recreated, or is no longer the default; leave standard untouched"
fi

dep_line=$(k -n "$NS" get deploy phoenix-writer -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}{"|"}{.status.availableReplicas}' 2>/dev/null)
IFS='|' read -r dep_nonce dep_gen dep_rep dep_avail <<EOT
$dep_line
EOT
if [ "$dep_nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-writer in $NS is not the one that was deployed (recreated or missing); leave it untouched"
elif [ "$dep_gen" != "2" ]; then
  say_fail "Deployment phoenix-writer in $NS was edited after it was deployed (generation ${dep_gen:-unset}); leave it untouched"
elif [ "$dep_rep" != "1" ] || [ "$dep_avail" != "1" ]; then
  say_fail "Deployment phoenix-writer in $NS is not running 1 available replica (spec=${dep_rep:-0}, available=${dep_avail:-0})"
fi

# 2. StorageClass ledger-csi: edited in place (original UID/nonce) with
#    allowVolumeExpansion: true.
sc_line=$(k get storageclass ledger-csi -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.uid}{"|"}{.provisioner}{"|"}{.allowVolumeExpansion}{"|"}{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}' 2>/dev/null)
if [ -z "$sc_line" ]; then
  say_fail "StorageClass ledger-csi is missing"
else
  IFS='|' read -r sc_nonce sc_uid sc_prov sc_expand sc_default <<EOT
$sc_line
EOT
  if [ "$sc_nonce" != "$SEV_NONCE" ] || { [ -n "$want_sc_uid" ] && [ "$(sha256_of "$SEV_NONCE:$sc_uid")" != "$want_sc_uid" ]; }; then
    say_fail "StorageClass ledger-csi was deleted and recreated; enable allowVolumeExpansion on the existing StorageClass in place"
  fi
  if [ "$sc_prov" != "hostpath.csi.k8s.io" ]; then
    say_fail "StorageClass ledger-csi provisioner is '${sc_prov}'; expected hostpath.csi.k8s.io"
  fi
  if [ "$sc_expand" != "true" ]; then
    say_fail "StorageClass ledger-csi has allowVolumeExpansion=${sc_expand:-false}; set allowVolumeExpansion: true in place"
  fi
  if [ "$sc_default" = "true" ]; then
    say_fail "StorageClass ledger-csi was marked as a default class; standard stays the only default"
  fi
fi

# 3. PersistentVolumeClaim phoenix-ledger-data: original UID/nonce, Bound,
#    requested 5Gi, capacity 5Gi, and bound PV capacity 5Gi.
pvc_line=$(k -n "$NS" get pvc phoenix-ledger-data -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.uid}{"|"}{.status.phase}{"|"}{.spec.storageClassName}{"|"}{.spec.resources.requests.storage}{"|"}{.status.capacity.storage}{"|"}{.spec.volumeName}' 2>/dev/null)
if [ -z "$pvc_line" ]; then
  say_fail "PersistentVolumeClaim phoenix-ledger-data in $NS is missing"
else
  IFS='|' read -r pvc_nonce pvc_uid pvc_phase pvc_sc pvc_req pvc_cap pv_name <<EOT
$pvc_line
EOT
  if [ "$pvc_nonce" != "$SEV_NONCE" ] || { [ -n "$want_pvc_uid" ] && [ "$(sha256_of "$SEV_NONCE:$pvc_uid")" != "$want_pvc_uid" ]; }; then
    say_fail "PersistentVolumeClaim phoenix-ledger-data in $NS was deleted and recreated; expand the existing claim in place"
  fi
  if [ "$pvc_sc" != "ledger-csi" ]; then
    say_fail "PersistentVolumeClaim phoenix-ledger-data uses StorageClass '${pvc_sc}'; expected ledger-csi"
  fi
  if [ "$pvc_phase" != "Bound" ] || [ -z "$pv_name" ]; then
    say_fail "PersistentVolumeClaim phoenix-ledger-data is ${pvc_phase:-Pending} (expected Bound)"
  else
    if [ -n "$want_pv_name" ] && [ "$(sha256_of "$SEV_NONCE:$pv_name")" != "$want_pv_name" ]; then
      say_fail "PersistentVolumeClaim phoenix-ledger-data is bound to a different PersistentVolume ($pv_name); expand the original volume in place"
    fi
    pv_line=$(k get pv "$pv_name" -o jsonpath='{.spec.capacity.storage}{"|"}{.spec.storageClassName}{"|"}{.spec.csi.driver}' 2>/dev/null)
    IFS='|' read -r pv_cap pv_sc pv_driver <<EOT
$pv_line
EOT
    if [ "$pv_cap" != "5Gi" ]; then
      say_fail "bound PersistentVolume $pv_name reports spec.capacity.storage=${pv_cap:-unset}; expected 5Gi"
    fi
    if [ "$pv_sc" != "ledger-csi" ] || [ "$pv_driver" != "hostpath.csi.k8s.io" ]; then
      say_fail "bound PersistentVolume $pv_name is not backed by StorageClass ledger-csi and CSI driver hostpath.csi.k8s.io (sc=${pv_sc:-unset}, driver=${pv_driver:-unset})"
    fi
  fi
  if [ "$pvc_req" != "5Gi" ]; then
    say_fail "PersistentVolumeClaim phoenix-ledger-data requests ${pvc_req:-unset}; expand spec.resources.requests.storage to 5Gi"
  fi
  if [ "$pvc_cap" != "5Gi" ]; then
    say_fail "PersistentVolumeClaim phoenix-ledger-data reports status.capacity.storage=${pvc_cap:-unset}; wait for the CSI resizer to finish expanding it to 5Gi"
  fi
fi

# 4. Live workload & original /data/ledger.seq intact.
if [ "$fail" -eq 0 ]; then
  if ! rolled_out phoenix-writer "$NS"; then
    say_fail "Deployment phoenix-writer in $NS is not rolled out and ready"
  else
    pod=$(live_pod phoenix-writer)
    if [ -z "$pod" ]; then
      say_fail "expected exactly one live phoenix-writer Pod in $NS"
    else
      want_marker="seq-$(sha256_of "$SEV_NONCE:ledger-seq" | cut -c1-16)"
      got_marker=$(k -n "$NS" exec "$pod" -- cat /data/ledger.seq </dev/null 2>/dev/null | tr -d '\r\n') || true
      if [ "$got_marker" != "$want_marker" ]; then
        say_fail "/data/ledger.seq inside $pod does not hold the original sequence marker (got '${got_marker:-missing}'); the claim data must survive expansion"
      fi
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: StorageClass ledger-csi allows expansion, PVC phoenix-ledger-data and its bound PV expanded in place to 5Gi, and phoenix-writer preserved /data/ledger.seq"

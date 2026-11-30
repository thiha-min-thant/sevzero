#!/usr/bin/env bash
# Grades k8s/storage/volume-by-hand. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - a hostPath volume in the Deployment instead of a volume and a claim
#   - a claim without the class: it gets the default class and an empty,
#     dynamically provisioned volume
#   - reclaim policy Delete; a volume of another size or access mode
#   - a writable mount; a mount somewhere else
#   - a ConfigMap with a copied INDEX at the path
#   - recreating the Deployment, or changing its image or command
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

: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR" || exit 2
# from_manifest FILE JSONPATH: a field of an object as its manifest has it,
# read with a client-side dry run (nothing is created).
from_manifest() {
  kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null
}
# rolled_out DEPLOY NAMESPACE: every replica runs the current pod template
# and is available. Waits up to 45 s; changes nothing.
rolled_out() {
  kubectl -n "$2" rollout status "deploy/$1" --timeout=45s >/dev/null 2>&1 || return 1
  local line want updated available total
  line=$(k -n "$2" get deploy "$1" -o jsonpath='{.spec.replicas}{"|"}{.status.updatedReplicas}{"|"}{.status.availableReplicas}{"|"}{.status.replicas}' 2>/dev/null)
  IFS='|' read -r want updated available total <<EOT
$line
EOT
  [ -n "$want" ] && [ "$updated" = "$want" ] && [ "$available" = "$want" ] && [ "$total" = "$want" ]
}
# live_pod APP: the name of the one pod with that app label that is not being
# deleted; nothing unless there is exactly one. kubectl logs deploy/NAME may
# pick a pod that a rollout has just replaced and that has not gone yet.
live_pod() {
  local pods
  pods=$(k -n "$NS" get pods -l "app=$1" -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep '^|' | cut -d'|' -f2)
  if [ "$(printf '%s\n' "$pods" | grep -c .)" -eq 1 ]; then
    printf '%s' "$pods"
  fi
}
# mount_at JSON PATH: the entry of a volumeMounts array (as jsonpath prints
# it) that is mounted at PATH, with or without a trailing slash; empty if
# there is none.
mount_at() {
  printf '%s' "$1" | tr '{' '\n' | grep -E "\"mountPath\":\"$2/?\"" | head -n 1
}
# sha256_of TEXT: the hex digest, with whichever tool the host has.
sha256_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | sha256sum)
  else
    digest=$(printf '%s' "$1" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}

SPEC='{.spec.template.spec'

# 1. The volume: made by hand, pointing at the archive, kept when released.
line=$(k get pv ledger-archive -o jsonpath='{.spec.capacity.storage}{"|"}{.spec.accessModes}{"|"}{.spec.hostPath.path}{"|"}{.spec.persistentVolumeReclaimPolicy}{"|"}{.spec.storageClassName}{"|"}{.status.phase}{"|"}{.spec.claimRef.namespace}/{.spec.claimRef.name}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no PersistentVolume ledger-archive"
else
  IFS='|' read -r size modes path policy class phase claim <<EOT
$line
EOT
  if [ "$size" != "1Gi" ]; then
    say_fail "PersistentVolume ledger-archive has capacity ${size:-unset}; asked for: 1Gi"
  fi
  if [ "$modes" != '["ReadOnlyMany"]' ]; then
    say_fail "PersistentVolume ledger-archive has access modes ${modes:-none}; asked for: ReadOnlyMany and no other"
  fi
  case "$path" in
    /var/lib/ledger/archive|/var/lib/ledger/archive/) ;;
    *) say_fail "PersistentVolume ledger-archive is not a hostPath volume at /var/lib/ledger/archive (hostPath: ${path:-none})" ;;
  esac
  if [ "$policy" != "Retain" ]; then
    say_fail "PersistentVolume ledger-archive has reclaim policy ${policy:-unset}; only Retain leaves the data on the node when the claim is deleted"
  fi
  if [ "$class" != "manual" ]; then
    say_fail "PersistentVolume ledger-archive has storage class name '${class}'; asked for: manual"
  fi
  if [ "$phase" != "Bound" ] || [ "$claim" != "$NS/archive-data" ]; then
    say_fail "PersistentVolume ledger-archive is ${phase:-not there}, bound to '${claim#/}'; it has to be Bound to the claim archive-data in $NS (kubectl get pv,pvc -A)"
  fi
fi

# 2. The claim, bound to that volume and no other.
line=$(k -n "$NS" get pvc archive-data -o jsonpath='{.status.phase}{"|"}{.spec.volumeName}{"|"}{.spec.storageClassName}{"|"}{.spec.accessModes}{"|"}{.spec.resources.requests.storage}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no PersistentVolumeClaim archive-data in $NS"
else
  IFS='|' read -r phase volume class modes size <<EOT
$line
EOT
  if [ "$class" != "manual" ]; then
    say_fail "PersistentVolumeClaim archive-data is of storage class '${class}'; with any other class than the volume's (manual) it cannot bind to it, and the default class provisions a new, empty volume"
  elif [ "$phase" != "Bound" ] || [ "$volume" != "ledger-archive" ]; then
    say_fail "PersistentVolumeClaim archive-data is ${phase:-Pending}, on volume '${volume}'; it has to be Bound to ledger-archive (kubectl -n $NS describe pvc archive-data says why not)"
  fi
  if [ "$modes" != '["ReadOnlyMany"]' ] || [ "$size" != "1Gi" ]; then
    say_fail "PersistentVolumeClaim archive-data asks for ${size:-nothing}, ${modes:-no access mode}; asked for: 1Gi, ReadOnlyMany"
  fi
fi

# 3. The Deployment: the deployed one, same container, the claim mounted
#    read-only where the archive is expected.
line=$(k -n "$NS" get deploy phoenix-archive -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}'"$SPEC"'.volumes[?(@.persistentVolumeClaim.claimName=="archive-data")].name}' 2>/dev/null)
IFS='|' read -r nonce replicas volume <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-archive is not the one that was deployed (recreated or missing); edit it in place"
else
  if [ "$replicas" != "1" ]; then
    say_fail "phoenix-archive was scaled to ${replicas:-0} replicas; it runs 1"
  fi
  reference=$(from_manifest manifests/10-phoenix-archive.yaml "$SPEC"'.containers[0].image}{"|"}'"$SPEC"'.containers[0].command}')
  if [ -z "$reference" ]; then
    echo "check: could not read phoenix-archive's container from the manifest" >&2
    exit 2
  fi
  live=$(k -n "$NS" get deploy phoenix-archive -o jsonpath="$SPEC"'.containers[*].image}{"|"}'"$SPEC"'.containers[0].command}' 2>/dev/null)
  if [ "$live" != "$reference" ]; then
    say_fail "phoenix-archive's image or command was changed, or a container was added; only the volume and its mount are new"
  fi
  if [ -z "$volume" ]; then
    say_fail "phoenix-archive has no volume that uses the claim archive-data (spec.template.spec.volumes, persistentVolumeClaim.claimName)"
  else
    mount=$(mount_at "$(k -n "$NS" get deploy phoenix-archive -o jsonpath="$SPEC"'.containers[0].volumeMounts}' 2>/dev/null)" /var/lib/phoenix/archive)
    case "$mount" in
      *"\"name\":\"$volume\""*) ;;
      *) say_fail "the claim's volume ($volume) is not mounted at /var/lib/phoenix/archive in phoenix-archive's container" ;;
    esac
    case "$mount" in
      *'"readOnly":true'*) ;;
      *) say_fail "the mount at /var/lib/phoenix/archive is not read-only (readOnly: true on the volumeMount)" ;;
    esac
  fi
fi

# 4. It behaves: the pod that runs now shows the INDEX that lies on the node.
if [ "$fail" -eq 0 ]; then
  if ! rolled_out phoenix-archive "$NS"; then
    say_fail "the rollout of phoenix-archive has not finished (kubectl -n $NS rollout status deploy/phoenix-archive, kubectl -n $NS describe pod -l app=phoenix-archive)"
  else
    digest=$(sha256_of "$SEV_NONCE")
    want="archive: index archive-2025-$(printf '%s' "$digest" | cut -c1-12)"
    ok=0
    last=""
    for _ in $(seq 1 10); do
      pod=$(live_pod phoenix-archive)
      if [ -n "$pod" ]; then
        last=$(k -n "$NS" logs "$pod" --tail=1 2>/dev/null)
        case "$last" in
          *"$want") ok=1; break ;;
        esac
      fi
      sleep 3
    done
    if [ "$ok" -ne 1 ]; then
      say_fail "phoenix-archive does not show the archive that lies on the node; its latest line: $(printf '%s' "$last" | cut -d' ' -f2-)"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-archive reads the node's archive through the claim archive-data on the hand-made volume ledger-archive, which is kept when released"

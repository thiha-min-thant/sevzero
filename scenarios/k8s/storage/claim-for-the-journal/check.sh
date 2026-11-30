#!/usr/bin/env bash
# Grades k8s/storage/claim-for-the-journal. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - a hostPath volume, or a hand-made PersistentVolume with another class
#   - a claim with another name, size, access mode or class
#   - the claim created and never mounted, or mounted somewhere else
#   - the claim mounted and the pod never replaced (nothing shown to hold)
#   - changing the command so that it prints another count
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
# untouched DEPLOY NAMESPACE REPLICAS: the Deployment is the one setup
# deployed (nonce), has not been edited since (generation 2) and still asks
# for the replicas it was deployed with.
untouched() {
  local name=$1 ns=$2 want=$3 line nonce generation replicas
  line=$(k -n "$ns" get deploy "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}' 2>/dev/null)
  IFS='|' read -r nonce generation replicas <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "Deployment $name in $ns is not the one that was deployed (recreated or missing); it was not to be touched"
  elif [ "$generation" != "2" ]; then
    say_fail "Deployment $name in $ns was edited after it was deployed (generation ${generation:-unset}); it was not to be changed"
  elif [ "$replicas" != "$want" ]; then
    say_fail "Deployment $name in $ns was scaled to ${replicas:-0} replicas; it runs $want"
  fi
}

: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR" || exit 2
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
# from_manifest FILE JSONPATH: a field of an object as its manifest has it,
# read with a client-side dry run (nothing is created).
from_manifest() {
  kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null
}
# mount_at JSON PATH: the entry of a volumeMounts array (as jsonpath prints
# it) that is mounted at PATH, with or without a trailing slash; empty if
# there is none.
mount_at() {
  printf '%s' "$1" | tr '{' '\n' | grep -E "\"mountPath\":\"$2/?\"" | head -n 1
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

SPEC='{.spec.template.spec'

line=$(k -n "$NS" get deploy phoenix-archive -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}{.spec.template.spec.containers[*].name}{"|"}{.spec.template.spec.containers[*].image}' 2>/dev/null)
IFS='|' read -r nonce replicas names images <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-archive is not the one that was deployed (recreated or missing); edit it in place"
fi
if [ "$replicas" != "1" ] || [ "$names" != "archive" ] || [ "$images" != "quay.io/curl/curl:8.22.0" ]; then
  say_fail "the pod must keep its one container, archive, with its image, and one replica (containers: ${names:-none}; images: ${images:-none}; replicas: ${replicas:-0})"
fi
live=$(k -n "$NS" get deploy phoenix-archive -o jsonpath="$SPEC"'.containers[0].command[2]}' 2>/dev/null)
reference=$(from_manifest manifests/10-phoenix-archive.yaml "$SPEC"'.containers[0].command[2]}')
if [ -z "$reference" ]; then
  echo "check: could not read the reference command from the manifest" >&2
  exit 2
fi
if [ "$live" != "$reference" ]; then
  say_fail "the archive container's command was changed; only its volume is to change"
fi

# The claim, as asked for.
phase=""
claim=$(k -n "$NS" get pvc ledger-archive -o jsonpath='{.status.phase}{"|"}{.spec.accessModes}{"|"}{.spec.resources.requests.storage}{"|"}{.spec.storageClassName}' 2>/dev/null)
if [ -z "$claim" ]; then
  say_fail "there is no PersistentVolumeClaim ledger-archive in $NS"
else
  IFS='|' read -r phase modes size class <<EOT
$claim
EOT
  # 1024Mi is the same request written another way.
  if [ "$size" = "1024Mi" ]; then size=1Gi; fi
  if [ "$modes" != '["ReadWriteOnce"]' ] || [ "$size" != "1Gi" ] || [ "$class" != "standard" ]; then
    say_fail "the claim asks for ${size:-no size}, ${modes:-no access mode}, class ${class:-unset}; asked for: 1Gi, ReadWriteOnce, standard"
  fi
fi

# Mounted where the journal is written.
mount=$(mount_at "$(k -n "$NS" get deploy phoenix-archive -o jsonpath="$SPEC"'.containers[0].volumeMounts}' 2>/dev/null)" /var/lib/ledger/archive)
volume=$(printf '%s' "$mount" | sed -n 's/.*"name":"\([^"]*\)".*/\1/p')
if [ -z "$volume" ]; then
  say_fail "the archive container has no volume mounted at /var/lib/ledger/archive"
else
  claimed=$(k -n "$NS" get deploy phoenix-archive -o jsonpath="$SPEC"'.volumes[?(@.name=="'"$volume"'")].persistentVolumeClaim.claimName}' 2>/dev/null)
  if [ "$claimed" != "ledger-archive" ]; then
    say_fail "the volume at /var/lib/ledger/archive is not the claim ledger-archive (claimName: ${claimed:-none}); the journal still lives and dies with the pod"
  fi
fi

# It holds: the claim is bound and the running pod found an older journal.
if [ "$fail" -eq 0 ]; then
  if [ "$phase" != "Bound" ]; then
    say_fail "the claim is ${phase:-not there}, not Bound (kubectl -n $NS describe pvc ledger-archive)"
  elif ! rolled_out phoenix-archive "$NS"; then
    say_fail "phoenix-archive has not finished rolling out (kubectl -n $NS get pods)"
  else
    # The pod that runs now, not the one the last rollout is still removing.
    pod=$(live_pod phoenix-archive)
    started=""
    if [ -n "$pod" ]; then
      started=$(k -n "$NS" logs "$pod" --tail=5 2>/dev/null | grep 'lines from before this start' | tail -n 1)
    fi
    case "$started" in
      *'the journal has 0 lines from before this start') say_fail "the running pod started on an empty journal: it is the first pod on the claim. Replace it once (kubectl -n $NS rollout restart deploy/phoenix-archive) and check again" ;;
      *'the journal has '[1-9]*' lines from before this start') ;;
      *) say_fail "the running pod has not logged what it found at its start; it logs: ${started:-nothing}" ;;
    esac
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the journal is on the claim ledger-archive and outlived the pod that wrote it"

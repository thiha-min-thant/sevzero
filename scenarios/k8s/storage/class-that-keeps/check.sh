#!/usr/bin/env bash
# Grades k8s/storage/class-that-keeps. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - a claim of the class standard, with the volume's reclaim policy patched
#     to Retain afterwards (the volume is of the wrong class)
#   - recreating standard with another reclaim policy, or making the new
#     class the default
#   - a volume made by hand for the claim
#   - an emptyDir in phoenix-audit instead of the claim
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

untouched phoenix-audit "$NS" 1
line=$(k get storageclass standard -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.provisioner}{"|"}{.reclaimPolicy}{"|"}{.volumeBindingMode}{"|"}{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}' 2>/dev/null)
if [ "$line" != "$SEV_NONCE|rancher.io/local-path|Delete|WaitForFirstConsumer|true" ]; then
  say_fail "StorageClass standard was changed or recreated, or is no longer the default; it stays as it was and the new class stands beside it"
fi

# 1. The class that was asked for.
line=$(k get storageclass ledger-retain -o jsonpath='{.provisioner}{"|"}{.reclaimPolicy}{"|"}{.volumeBindingMode}{"|"}{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no StorageClass ledger-retain (kubectl get storageclass)"
else
  IFS='|' read -r provisioner policy binding default <<EOT
$line
EOT
  if [ "$provisioner" != "rancher.io/local-path" ]; then
    say_fail "StorageClass ledger-retain names the provisioner '${provisioner}'; the same as standard is rancher.io/local-path, and no other provisioner runs here"
  fi
  if [ "$policy" != "Retain" ]; then
    say_fail "StorageClass ledger-retain has reclaim policy ${policy:-Delete}; asked for: Retain"
  fi
  if [ "$binding" != "WaitForFirstConsumer" ]; then
    say_fail "StorageClass ledger-retain has volume binding mode ${binding:-Immediate}; asked for: WaitForFirstConsumer"
  fi
  if [ "$default" = "true" ]; then
    say_fail "StorageClass ledger-retain is marked as a default class; standard stays the only default"
  fi
fi

# 2. The claim, of that class, on a volume the provisioner made and that is
#    kept when the claim goes.
line=$(k -n "$NS" get pvc audit-log -o jsonpath='{.status.phase}{"|"}{.spec.storageClassName}{"|"}{.spec.accessModes}{"|"}{.spec.resources.requests.storage}{"|"}{.spec.volumeName}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no PersistentVolumeClaim audit-log in $NS"
else
  IFS='|' read -r phase class modes size volume <<EOT
$line
EOT
  if [ "$class" != "ledger-retain" ]; then
    say_fail "PersistentVolumeClaim audit-log is of class '${class}'; asked for: ledger-retain (a claim's class cannot be changed: delete the claim and create it again)"
  fi
  if [ "$modes" != '["ReadWriteOnce"]' ] || [ "$size" != "1Gi" ]; then
    say_fail "PersistentVolumeClaim audit-log asks for ${size:-nothing}, ${modes:-no access mode}; asked for: 1Gi, ReadWriteOnce"
  fi
  if [ "$phase" != "Bound" ] || [ -z "$volume" ]; then
    say_fail "PersistentVolumeClaim audit-log is ${phase:-Pending}; with WaitForFirstConsumer it binds when phoenix-audit's Pod is scheduled (kubectl -n $NS describe pvc audit-log)"
  else
    line=$(k get pv "$volume" -o jsonpath='{.spec.storageClassName}{"|"}{.spec.persistentVolumeReclaimPolicy}{"|"}{.metadata.annotations.pv\.kubernetes\.io/provisioned-by}' 2>/dev/null)
    IFS='|' read -r pv_class pv_policy pv_by <<EOT
$line
EOT
    if [ "$pv_by" != "rancher.io/local-path" ]; then
      say_fail "the volume $volume behind the claim was not provisioned by the cluster (pv.kubernetes.io/provisioned-by: ${pv_by:-unset}); a class provisions it, nobody makes it by hand"
    fi
    if [ "$pv_class" != "ledger-retain" ] || [ "$pv_policy" != "Retain" ]; then
      say_fail "the volume $volume behind the claim is of class '${pv_class}' with reclaim policy ${pv_policy:-unset}; a volume provisioned through ledger-retain is of that class and is retained"
    fi
  fi
fi

# 3. It behaves: phoenix-audit runs and writes its log to the volume.
if [ "$fail" -eq 0 ]; then
  if ! rolled_out phoenix-audit "$NS"; then
    say_fail "phoenix-audit is not running yet (kubectl -n $NS describe pod -l app=phoenix-audit)"
  else
    pod=$(live_pod phoenix-audit)
    last=""
    ok=0
    for _ in $(seq 1 8); do
      if [ -n "$pod" ]; then
        last=$(k -n "$NS" logs "$pod" --tail=1 2>/dev/null)
        case "$last" in
          *'phoenix-audit: entry '*' written, '*) ok=1; break ;;
        esac
      fi
      sleep 3
      pod=$(live_pod phoenix-audit)
    done
    if [ "$ok" -ne 1 ]; then
      say_fail "phoenix-audit is not writing its audit log; its latest line: $(printf '%s' "$last" | cut -d' ' -f2-)"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the claim audit-log is bound to a volume that the cluster provisioned through ledger-retain and that is retained, and phoenix-audit writes to it"

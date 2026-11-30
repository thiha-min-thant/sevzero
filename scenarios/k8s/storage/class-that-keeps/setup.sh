#!/usr/bin/env bash
# Prepares the starting state for k8s/storage/class-that-keeps: a Deployment
# whose Pod waits for a claim that does not exist, in a cluster whose only
# StorageClass deletes volumes with their claims. The trainee creates the
# class and the claim. Runs on the host with kubectl only, written for
# bash 3.2.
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
  kubectl --request-timeout=10s -n "$NS" get all >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}

# The class the scenario is built around is kind's own.
line=$(k get storageclass standard -o jsonpath='{.provisioner}{"|"}{.reclaimPolicy}{"|"}{.volumeBindingMode}' 2>/dev/null || true)
[ "$line" = "rancher.io/local-path|Delete|WaitForFirstConsumer" ] || die "the cluster's StorageClass standard is not what this scenario expects (found: ${line:-none})"
kubectl -n local-path-storage rollout status deploy/local-path-provisioner --timeout="$(budget 120)s" >/dev/null \
  || die "the volume provisioner is not running"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k apply -f manifests/10-phoenix-audit.yaml >/dev/null || die "could not apply phoenix-audit"
# Neither is to be touched: nonce and generation 2 on the Deployment; the
# nonce on the class, whose fields check.sh compares (a StorageClass has no
# generation that moves).
k -n "$NS" annotate deploy phoenix-audit "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the Deployment"
k annotate storageclass standard "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the StorageClass"

# The starting state: the Pod is Pending for want of its claim.
seen=""
for _ in $(seq 1 40); do
  seen=$(k -n "$NS" get pods -l app=phoenix-audit -o jsonpath='{range .items[*]}{.status.phase}{"|"}{.status.conditions[?(@.type=="PodScheduled")].message}{"\n"}{end}' 2>/dev/null || true)
  case "$seen" in
    'Pending|'*'audit-log'*) break ;;
  esac
  sleep 3
done
case "$seen" in
  'Pending|'*'audit-log'*) ;;
  *) die "phoenix-audit's pod is not waiting for the claim audit-log (found: ${seen:-no pod})" ;;
esac
mark "phoenix-audit waits for a claim that does not exist"

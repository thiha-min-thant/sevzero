#!/usr/bin/env bash
# Prepares the starting state for k8s/networking/admin-policy-tiers:
# installs the official policy.networking.k8s.io/v1alpha1 CRDs and
# SIG-Network's kube-network-policies controller on top of kindnet, then
# deploys platform services in wren, tenant workloads + tenant-allow-all in
# ledger, and phoenix-drill (no NetworkPolicy) in gameday. Nothing is broken;
# the trainee creates AdminNetworkPolicy platform-guard and
# BaselineAdminNetworkPolicy default. Runs on the host with kubectl only,
# written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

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
  kubectl --request-timeout=10s -n kube-system get pods -l app=kube-network-policies -o wide >&2 || true
  for ns in wren ledger gameday; do
    echo "--- $ns" >&2
    kubectl --request-timeout=10s -n "$ns" get all,networkpolicy >&2 || true
    kubectl --request-timeout=10s -n "$ns" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 10 >&2 || true
  done
  exit 1
}
# wait_log NS DEPLOY PATTERN TRIES: true once one of the client's last two log
# lines matches, checked every 3 s and never past the deadline.
wait_log() {
  local ns=$1 deploy=$2 pattern=$3 tries=$4 i=0
  while [ "$i" -lt "$tries" ]; do
    if [ "$(date +%s)" -ge "$DEADLINE" ]; then return 1; fi
    if k -n "$ns" logs "deploy/$deploy" --tail=2 2>/dev/null | grep -E "$pattern" >/dev/null; then return 0; fi
    sleep 3
    i=$(( i + 1 ))
  done
  return 1
}

kubectl wait --for=condition=Ready nodes --all --timeout="$(budget 60)s" >/dev/null \
  || die "node did not become Ready"

# Install the policy.networking.k8s.io/v1alpha1 CRDs and wait for them to be
# Established before starting kube-network-policies so its informers sync cleanly.
k apply -f manifests/kube-network-policies/00-anp-crd.yaml \
  -f manifests/kube-network-policies/01-banp-crd.yaml >/dev/null \
  || die "could not apply AdminNetworkPolicy/BaselineAdminNetworkPolicy CRDs"
kubectl wait --for=condition=Established --timeout="$(budget 60)s" \
  crd/adminnetworkpolicies.policy.networking.k8s.io \
  crd/baselineadminnetworkpolicies.policy.networking.k8s.io >/dev/null \
  || die "AdminNetworkPolicy/BaselineAdminNetworkPolicy CRDs did not become Established"

k apply -f manifests/kube-network-policies/02-daemonset.yaml >/dev/null \
  || die "could not apply kube-network-policies DaemonSet"
kubectl -n kube-system rollout status ds/kube-network-policies --timeout="$(budget 150)s" >/dev/null \
  || die "kube-network-policies DaemonSet did not roll out"

synced=0
for _ in $(seq 1 20); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if k -n kube-system logs ds/kube-network-policies 2>/dev/null \
    | grep 'BaselineAdminNetworkPolicy' | grep 'Caches populated' >/dev/null; then
    synced=1
    break
  fi
  sleep 2
done
[ "$synced" -eq 1 ] || die "kube-network-policies did not finish populating ANP/BANP informer caches"
mark "kube-network-policies ready with ANP and BANP caches populated"

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create namespaces"
k apply -f manifests/10-wren-billing.yaml -f manifests/12-wren-status.yaml \
  -f manifests/15-wren-ops.yaml -f manifests/20-phoenix-api.yaml \
  -f manifests/25-phoenix-web.yaml -f manifests/30-phoenix-drill.yaml \
  -f manifests/40-tenant-policy.yaml >/dev/null \
  || die "could not apply workloads and ledger tenant policy"

# Tag the Deployments once so check.sh verifies identity (nonce) and
# untouched spec (generation 2), and tag ledger's tenant-allow-all policy.
k -n wren annotate deploy wren-billing wren-status wren-ops "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Deployments in wren"
k -n ledger annotate deploy phoenix-api phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Deployments in ledger"
k -n gameday annotate deploy phoenix-drill "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Deployment in gameday"
k -n ledger annotate networkpolicy tenant-allow-all "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag tenant-allow-all in ledger"

for target in wren/wren-billing wren/wren-status wren/wren-ops ledger/phoenix-api ledger/phoenix-web gameday/phoenix-drill; do
  ns=${target%%/*}
  d=${target##*/}
  kubectl -n "$ns" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null \
    || die "$target did not roll out"
done

wait_log wren wren-ops 'billing=open status=open$' 30 || die "wren-ops cannot reach wren-billing and wren-status at start"
wait_log ledger phoenix-web 'api=ok billing=open status=open$' 30 || die "phoenix-web cannot reach phoenix-api, wren-billing, and wren-status at start"
wait_log gameday phoenix-drill 'api=ok billing=open status=open$' 30 || die "phoenix-drill cannot reach phoenix-api, wren-billing, and wren-status at start"
mark "all callers reach phoenix-api, wren-billing, and wren-status at start"

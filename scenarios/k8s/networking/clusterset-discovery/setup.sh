#!/usr/bin/env bash
# Prepares the starting state for k8s/networking/clusterset-discovery: installs
# the Kubernetes MCS API CRDs (multicluster.x-k8s.io/v1alpha1), deploys
# wren-mcs with its clusterset.local DNS responder, configures cluster CoreDNS
# to forward clusterset.local to wren-mcs-dns, deploys phoenix-api and
# phoenix-archive in ledger (neither exported) and phoenix-web in gameday, and
# verifies that both clusterset.local probes fail with NXDOMAIN while
# cluster.local works. Runs on the host with kubectl only, bash 3.2.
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
  kubectl --request-timeout=10s -n gameday get all >&2 || true
  kubectl --request-timeout=10s -n wren get all >&2 || true
  kubectl --request-timeout=10s -n wren logs deploy/wren-mcs -c controller --tail=10 >&2 || true
  kubectl --request-timeout=10s -n wren logs deploy/wren-mcs -c dns --tail=10 >&2 || true
  exit 1
}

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

DNS_IP=10.96.53.54
BASE_COREFILE=$(k -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}') || die "could not read the cluster Corefile"
case "$BASE_COREFILE" in
  *'kubernetes cluster.local'*) ;;
  *) die "the cluster Corefile is not the one kubeadm writes; refusing to edit it" ;;
esac
image=$(k -n kube-system get deploy coredns -o jsonpath='{.spec.template.spec.containers[0].image}') || die "could not read the CoreDNS image"
[ -n "$image" ] || die "the CoreDNS Deployment names no image"

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create namespaces"
k apply -f manifests/10-mcs-crds.yaml >/dev/null || die "could not apply the MCS API CRDs"
kubectl wait --for=condition=Established --timeout="$(budget 60)s" \
  crd/serviceexports.multicluster.x-k8s.io crd/serviceimports.multicluster.x-k8s.io >/dev/null \
  || die "the MCS API CRDs were not established"

k apply -f manifests/20-phoenix-api.yaml -f manifests/25-phoenix-archive.yaml \
  -f manifests/30-phoenix-web.yaml -f manifests/40-wren-mcs-rbac.yaml >/dev/null \
  || die "could not apply workloads and RBAC"
sed "s|COREDNS_IMAGE|$image|" manifests/45-wren-mcs.yaml | k apply -f - >/dev/null || die "could not apply wren-mcs"

# Tag every Deployment (generation -> 2) and both CRDs (generation stays 1).
k -n "$NS" annotate deploy phoenix-api phoenix-archive "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Deployments in $NS"
k -n gameday annotate deploy phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag phoenix-web"
k -n wren annotate deploy wren-mcs "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag wren-mcs"
k annotate crd serviceexports.multicluster.x-k8s.io serviceimports.multicluster.x-k8s.io \
  "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag MCS CRDs"

kubectl -n wren rollout status deploy/wren-mcs --timeout="$(budget 120)s" >/dev/null || die "wren-mcs did not roll out"
kubectl -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget 120)s" >/dev/null || die "phoenix-api did not roll out"
kubectl -n "$NS" rollout status deploy/phoenix-archive --timeout="$(budget 120)s" >/dev/null || die "phoenix-archive did not roll out"
kubectl -n gameday rollout status deploy/phoenix-web --timeout="$(budget 120)s" >/dev/null || die "phoenix-web did not roll out"
mark "workloads and wren-mcs up"

corefile=$(printf '%s\n\nclusterset.local:53 {\n    errors\n    cache 2\n    forward . %s\n}\n' "$BASE_COREFILE" "$DNS_IP")
k -n kube-system create configmap coredns --from-literal=Corefile="$corefile" --dry-run=client -o yaml \
  | k -n kube-system replace -f - >/dev/null || die "could not update CoreDNS ConfigMap"
k -n kube-system rollout restart deploy/coredns >/dev/null || die "could not restart CoreDNS"
kubectl -n kube-system rollout status deploy/coredns --timeout="$(budget 120)s" >/dev/null || die "CoreDNS did not come back"
mark "CoreDNS forwards clusterset.local to $DNS_IP"

wait_log gameday phoenix-web 'api=fail\(curl 6\) archive=fail\(curl 6\) cluster=ok$' 30 \
  || die "phoenix-web does not see the expected starting state: $(k -n gameday logs deploy/phoenix-web --tail=2 2>/dev/null || true)"
exports=$(k -n "$NS" get serviceexports -o jsonpath='{range .items[*]}{.metadata.name} {end}' 2>/dev/null)
[ -z "$exports" ] || die "expected no ServiceExports at start, found: $exports"
imports=$(k -n "$NS" get serviceimports -o jsonpath='{range .items[*]}{.metadata.name} {end}' 2>/dev/null)
[ -z "$imports" ] || die "expected no ServiceImports at start, found: $imports"
mark "starting state verified: no ServiceExports yet, clusterset.local returns NXDOMAIN"

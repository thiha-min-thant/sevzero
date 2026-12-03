#!/usr/bin/env bash
# Prepares the starting state for k8s/networking/kube-proxy-nftables:
# kube-proxy running in iptables mode in kube-system, phoenix-api behind both
# a ClusterIP Service (phoenix-api) and a NodePort Service (phoenix-api-partner
# on 30080) in ledger, and phoenix-web probing both every two seconds. Runs on
# the host with kubectl only, written for bash 3.2.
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
  kubectl --request-timeout=10s -n kube-system get ds,pods,cm -l k8s-app=kube-proxy >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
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
# wait_log DEPLOY PATTERN TRIES: true once one of the client's last two log
# lines matches, checked every 3 s and never past the deadline.
wait_log() {
  local deploy=$1 pattern=$2 tries=$3 i=0
  while [ "$i" -lt "$tries" ]; do
    if [ "$(date +%s)" -ge "$DEADLINE" ]; then return 1; fi
    if k -n "$NS" logs "deploy/$deploy" --tail=2 2>/dev/null | grep -E "$pattern" >/dev/null; then return 0; fi
    sleep 3
    i=$(( i + 1 ))
  done
  return 1
}

# Verify kube-proxy starts in iptables mode on this cluster and record its
# original DaemonSet container spec and pod UID (hashed with the nonce).
kubectl -n kube-system rollout status ds/kube-proxy --timeout="$(budget 90)s" >/dev/null \
  || die "kube-proxy DaemonSet is not ready"
kp_pod=$(k -n kube-system get pods -l k8s-app=kube-proxy \
  -o jsonpath='{.items[0].metadata.name}' 2>/dev/null) || die "could not find kube-proxy pod"
kp_uid=$(k -n kube-system get pod "$kp_pod" \
  -o jsonpath='{.metadata.uid}' 2>/dev/null) || die "could not read kube-proxy pod UID"
k -n kube-system logs "$kp_pod" 2>/dev/null | grep 'Using iptables Proxier' >/dev/null \
  || die "expected kube-proxy to start in iptables mode; pod $kp_pod logs did not report Using iptables Proxier"
kp_spec=$(k -n kube-system get ds kube-proxy \
  -o jsonpath='{.spec.template.spec.containers[0].image}{"|"}{.spec.template.spec.containers[0].command}{"|"}{.spec.template.spec.containers[0].args}' 2>/dev/null) \
  || die "could not read DaemonSet kube-proxy spec"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k apply -f manifests/10-phoenix-api.yaml -f manifests/20-phoenix-web.yaml >/dev/null \
  || die "could not apply the workloads"

# Tag workloads and Services in ledger, and tag kube-proxy's ConfigMap and
# DaemonSet so check.sh detects delete-and-recreate shortcuts.
k -n "$NS" annotate deploy phoenix-api phoenix-web \
  "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Deployments"
k -n "$NS" annotate svc phoenix-api phoenix-api-partner \
  "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Services"
k -n kube-system annotate cm kube-proxy \
  "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag ConfigMap kube-proxy"
k -n kube-system annotate ds kube-proxy \
  "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag DaemonSet kube-proxy"
k annotate namespace "$NS" \
  "ledger.internal/kube-proxy-spec=$(sha256_of "$SEV_NONCE:$kp_spec")" \
  "ledger.internal/initial-kp-pod=$(sha256_of "$SEV_NONCE:$kp_uid")" \
  --overwrite >/dev/null \
  || die "could not record kube-proxy baseline hashes"

for d in phoenix-api phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done

wait_log phoenix-web 'clusterip=ok\(phoenix-api-[a-z0-9-]+\) nodeport=ok\(phoenix-api-[a-z0-9-]+\)$' 30 \
  || die "phoenix-web cannot reach phoenix-api via ClusterIP and NodePort at the start: $(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)"
mark "kube-proxy runs in iptables mode; ClusterIP and NodePort probes succeed"

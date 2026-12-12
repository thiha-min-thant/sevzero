#!/usr/bin/env bash
# Prepares the broken state for k8s/networking/fix-kube-proxy-cidr:
# 1. Deploys phoenix-archive and phoenix-web in namespace ledger and confirms
#    phoenix-archive is reachable.
# 2. Corrupts kube-system/cm/kube-proxy (mismatched clusterCIDR and invalid
#    proxy mode) and rolls ds/kube-proxy so kube-proxy fails to start.
# 3. Deploys phoenix-api + Service phoenix-api after kube-proxy is down so the
#    new Service has no ClusterIP rules programmed while phoenix-archive stays
#    reachable.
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
  kubectl --request-timeout=10s -n "$NS" get all,endpoints >&2 || true
  kubectl --request-timeout=10s -n kube-system get ds,pods,cm -l k8s-app=kube-proxy >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}
hash_uid() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$1" "$SEV_NONCE" | sha256sum)
  else
    digest=$(printf '%s:%s' "$1" "$SEV_NONCE" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}

kubectl -n kube-system rollout status ds/kube-proxy --timeout="$(budget 90)s" >/dev/null \
  || die "kube-proxy DaemonSet is not ready"
kubectl -n kube-system rollout status deploy/coredns --timeout="$(budget 90)s" >/dev/null \
  || die "CoreDNS is not ready"

kp_cm_uid=$(k -n kube-system get cm kube-proxy -o jsonpath='{.metadata.uid}') \
  || die "could not read ConfigMap kube-proxy uid"
kp_ds_uid=$(k -n kube-system get ds kube-proxy -o jsonpath='{.metadata.uid}') \
  || die "could not read DaemonSet kube-proxy uid"
kp_ds_spec=$(k -n kube-system get ds kube-proxy \
  -o jsonpath='{.spec.template.spec.containers[0].image}{"|"}{.spec.template.spec.containers[0].command}{"|"}{.spec.template.spec.containers[0].args}') \
  || die "could not read DaemonSet kube-proxy spec"
orig_kp_pod=$(k -n kube-system get pods -l k8s-app=kube-proxy -o jsonpath='{.items[0].metadata.name}') \
  || die "could not read initial kube-proxy pod"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/10-phoenix-archive.yaml >/dev/null || die "could not apply phoenix-archive"
k apply -f manifests/20-phoenix-web.yaml >/dev/null || die "could not apply phoenix-web"

kubectl -n "$NS" rollout status deploy/phoenix-archive --timeout="$(budget 120)s" >/dev/null \
  || die "phoenix-archive did not roll out"
kubectl -n "$NS" rollout status deploy/phoenix-web --timeout="$(budget 120)s" >/dev/null \
  || die "phoenix-web did not roll out"

arc_ok=0
for _ in $(seq 1 25); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if k -n "$NS" logs deploy/phoenix-web --tail=2 2>/dev/null | grep -E 'archive=ok\(phoenix-archive-[a-z0-9-]+\)$' >/dev/null; then
    arc_ok=1
    break
  fi
  sleep 2
done
[ "$arc_ok" -eq 1 ] || die "phoenix-web did not reach phoenix-archive before fault injection"

# Corrupt kube-proxy ConfigMap with a mismatched clusterCIDR and an invalid mode.
k -n kube-system get cm kube-proxy -o yaml \
  | sed -e 's/^\([[:space:]]*clusterCIDR:[[:space:]]*\).*$/\110.99.0.0\/16/' \
        -e 's/^\([[:space:]]*mode:[[:space:]]*\).*$/\1invalid-proxy/' \
  | k replace -f - >/dev/null || die "could not update ConfigMap kube-proxy"

k -n kube-system rollout restart ds/kube-proxy >/dev/null || die "could not restart ds/kube-proxy"

# Wait for the original kube-proxy pod to be replaced by a failing pod.
kp_broken=0
for _ in $(seq 1 30); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  pods_out=$(k -n kube-system get pods -l k8s-app=kube-proxy \
    -o jsonpath='{range .items[*]}{.metadata.name}|{.status.containerStatuses[0].ready}|{.status.phase}{"\n"}{end}' 2>/dev/null || true)
  if ! printf '%s\n' "$pods_out" | grep -F "${orig_kp_pod}|" >/dev/null \
    && printf '%s\n' "$pods_out" | grep -F '|false|' >/dev/null; then
    kp_broken=1
    break
  fi
  sleep 2
done
[ "$kp_broken" -eq 1 ] || die "kube-proxy did not enter a failing state after ConfigMap corruption"

# Deploy phoenix-api AFTER kube-proxy is down so its ClusterIP is never synced.
k apply -f manifests/30-phoenix-api.yaml >/dev/null || die "could not apply phoenix-api"
kubectl -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget 120)s" >/dev/null \
  || die "phoenix-api did not roll out"

api_deploy_uid=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.uid}') || die "could not read phoenix-api deploy uid"
api_svc_uid=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.uid}') || die "could not read phoenix-api svc uid"
arc_deploy_uid=$(k -n "$NS" get deploy phoenix-archive -o jsonpath='{.metadata.uid}') || die "could not read phoenix-archive deploy uid"
arc_svc_uid=$(k -n "$NS" get svc phoenix-archive -o jsonpath='{.metadata.uid}') || die "could not read phoenix-archive svc uid"
web_deploy_uid=$(k -n "$NS" get deploy phoenix-web -o jsonpath='{.metadata.uid}') || die "could not read phoenix-web deploy uid"

k annotate namespace "$NS" \
  "ledger.internal/api-deploy-uid-hash=$(hash_uid "$api_deploy_uid")" \
  "ledger.internal/api-svc-uid-hash=$(hash_uid "$api_svc_uid")" \
  "ledger.internal/archive-deploy-uid-hash=$(hash_uid "$arc_deploy_uid")" \
  "ledger.internal/archive-svc-uid-hash=$(hash_uid "$arc_svc_uid")" \
  "ledger.internal/web-deploy-uid-hash=$(hash_uid "$web_deploy_uid")" \
  "ledger.internal/kp-cm-uid-hash=$(hash_uid "$kp_cm_uid")" \
  "ledger.internal/kp-ds-uid-hash=$(hash_uid "$kp_ds_uid")" \
  "ledger.internal/kp-ds-spec-hash=$(hash_uid "$kp_ds_spec")" \
  --overwrite >/dev/null \
  || die "could not annotate namespace $NS with baseline hashes"

# Wait for the symptom: phoenix-api is unreachable while phoenix-archive stays ok.
broken=0
for _ in $(seq 1 25); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if k -n "$NS" logs deploy/phoenix-web --tail=2 2>/dev/null | grep -E 'api=unreachable archive=ok\(phoenix-archive-[a-z0-9-]+\)$' >/dev/null; then
    broken=1
    break
  fi
  sleep 2
done
[ "$broken" -eq 1 ] || die "phoenix-web did not log api=unreachable archive=ok after deploying phoenix-api"
mark "kube-proxy broken via ConfigMap; phoenix-api ClusterIP unreachable while phoenix-archive stays ok"

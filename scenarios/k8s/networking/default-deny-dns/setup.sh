#!/usr/bin/env bash
# Plants the incident for k8s/networking/default-deny-dns: deploys the
# workloads, proves the calls work, then applies the security team's two
# NetworkPolicies and waits for the SYMPTOM: phoenix-web can no longer call
# phoenix-api, and (which proves the CNI enforces policies at all) can no
# longer reach phoenix-archive either. Runs on the host with kubectl only,
# written for bash 3.2.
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

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create the namespaces"
k apply -f manifests/10-phoenix-api.yaml -f manifests/15-phoenix-archive.yaml -f manifests/20-phoenix-web.yaml >/dev/null \
  || die "could not apply the workloads"
# The nonce on a Deployment lets check.sh tell the deployed object from a
# recreated look-alike; this is its only update, so metadata.generation is 2.
k -n "$NS" annotate deploy phoenix-web phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"
k -n ledger-db annotate deploy phoenix-archive "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag phoenix-archive"
kubectl -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget 120)s" >/dev/null || die "phoenix-api did not roll out"
kubectl -n ledger-db rollout status deploy/phoenix-archive --timeout="$(budget 120)s" >/dev/null || die "phoenix-archive did not roll out"
kubectl -n "$NS" rollout status deploy/phoenix-web --timeout="$(budget 120)s" >/dev/null || die "phoenix-web did not roll out"
wait_log phoenix-web 'api=ok archive=open' 30 || die "phoenix-web never reached both services before the lockdown"
mark "workloads up, both calls answered"

k apply -f manifests/30-network-policies.yaml >/dev/null || die "could not apply the NetworkPolicies"
mark "NetworkPolicies applied"

if wait_log phoenix-web 'api=fail\(curl [0-9]+\) archive=blocked' 40; then
  mark "phoenix-web is cut off from phoenix-api"
  exit 0
fi
if k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null | grep 'archive=open' >/dev/null; then
  die "the NetworkPolicies have no effect: this cluster's network plugin does not enforce NetworkPolicy"
fi
die "phoenix-web never reported the failure"

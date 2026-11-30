#!/usr/bin/env bash
# Plants the incident for k8s/dns/stub-zone-nowhere: deploys the partner
# zone's resolver (wren-dns) and the workloads, hands partner.internal to
# wren-dns in the cluster Corefile and proves the name resolves, then points
# the forward at the address wren-dns had before its move and waits for the
# SYMPTOM: phoenix-reporter cannot resolve the partner name while
# cluster.local still works. Runs on the host with kubectl only, written for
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

RIGHT=10.96.53.53   # the wren-dns Service
STALE=10.96.53.35   # where the Corefile still points: nothing lives there

# set_forward ADDRESS: the cluster Corefile as kubeadm wrote it, plus the
# stub zone forwarding to ADDRESS; then a restart, so that the state does not
# depend on when the reload plugin next looks.
set_forward() {
  local corefile
  corefile=$(printf '%s\n\npartner.internal:53 {\n    errors\n    cache 5\n    forward . %s\n}\n' "$BASE_COREFILE" "$1")
  k -n kube-system create configmap coredns --from-literal=Corefile="$corefile" --dry-run=client -o yaml \
    | k -n kube-system replace -f - >/dev/null || die "could not write the Corefile"
  k -n kube-system rollout restart deploy/coredns >/dev/null || die "could not restart CoreDNS"
  kubectl -n kube-system rollout status deploy/coredns --timeout="$(budget 120)s" >/dev/null || die "CoreDNS did not come back"
}

BASE_COREFILE=$(k -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}') || die "could not read the cluster Corefile"
case "$BASE_COREFILE" in
  *'kubernetes cluster.local'*) ;;
  *) die "the cluster Corefile is not the one kubeadm writes; refusing to edit it" ;;
esac
image=$(k -n kube-system get deploy coredns -o jsonpath='{.spec.template.spec.containers[0].image}') || die "could not read the CoreDNS image"
[ -n "$image" ] || die "the CoreDNS Deployment names no image"

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create the namespaces"
sed "s|COREDNS_IMAGE|$image|" manifests/10-wren-dns.yaml | k apply -f - >/dev/null || die "could not apply wren-dns"
k apply -f manifests/15-phoenix-archive.yaml -f manifests/20-phoenix-reporter.yaml >/dev/null || die "could not apply the workloads"
# The nonce on a Deployment lets check.sh tell the deployed object from a
# recreated look-alike; this is its only update, so metadata.generation is 2.
k -n "$NS" annotate deploy phoenix-archive phoenix-reporter "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"
k -n wren annotate deploy wren-dns "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag wren-dns"
kubectl -n wren rollout status deploy/wren-dns --timeout="$(budget 120)s" >/dev/null || die "wren-dns did not roll out"
kubectl -n "$NS" rollout status deploy/phoenix-archive --timeout="$(budget 120)s" >/dev/null || die "phoenix-archive did not roll out"
kubectl -n "$NS" rollout status deploy/phoenix-reporter --timeout="$(budget 120)s" >/dev/null || die "phoenix-reporter did not roll out"
mark "workloads up"

set_forward "$RIGHT"
wait_log phoenix-reporter 'partner=ok cluster=ok' 25 || die "the partner zone never resolved through wren-dns before the break"
mark "partner.internal resolves through wren-dns"

set_forward "$STALE"
wait_log phoenix-reporter 'partner=fail\(curl [0-9]+\) cluster=ok' 30 || die "phoenix-reporter never reported the failure"
mark "phoenix-reporter cannot resolve the partner name"

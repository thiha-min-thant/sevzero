#!/usr/bin/env bash
# Prepares the starting state for k8s/networking/archive-ingress: the archive
# in ledger-db and three callers that all get through. Nothing is broken; the
# trainee writes the policy that lets one of them in. Runs on the host with
# kubectl only, written for bash 3.2.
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

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create the namespaces"
k apply -f manifests/10-phoenix-archive.yaml -f manifests/20-phoenix-web.yaml \
  -f manifests/21-phoenix-reporter.yaml -f manifests/22-wren-probe.yaml >/dev/null || die "could not apply the workloads"
# The nonce on a Deployment lets check.sh tell the deployed object from a
# recreated look-alike; this is its only update, so metadata.generation is 2.
k -n "$NS" annotate deploy phoenix-web phoenix-reporter "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments in $NS"
k -n ledger-db annotate deploy phoenix-archive wren-probe "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments in ledger-db"
kubectl -n ledger-db rollout status deploy/phoenix-archive --timeout="$(budget 150)s" >/dev/null || die "phoenix-archive did not roll out"
for d in phoenix-web phoenix-reporter; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done
kubectl -n ledger-db rollout status deploy/wren-probe --timeout="$(budget 120)s" >/dev/null || die "wren-probe did not roll out"

# The starting state: all three callers get through.
open=0
for _ in $(seq 1 30); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  open=0
  for target in "$NS/phoenix-web" "$NS/phoenix-reporter" "ledger-db/wren-probe"; do
    if k -n "${target%%/*}" logs "deploy/${target##*/}" --tail=1 2>/dev/null | grep 'archive=open' >/dev/null; then
      open=$(( open + 1 ))
    fi
  done
  if [ "$open" -eq 3 ]; then
    mark "all three callers reach the archive"
    exit 0
  fi
  sleep 3
done
kubectl --request-timeout=10s -n ledger-db get all >&2 || true
die "not every caller reached the archive at the start ($open of 3)"

#!/usr/bin/env bash
# Prepares the starting state for k8s/supply-chain/only-known-registries: two
# workloads in ledger and no restriction on where images come from. Nothing
# is broken; the trainee writes the admission policy. Runs on the host with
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
# admits NAMESPACE IMAGE: asks the API server whether it would create a Pod
# with that image there. A server-side dry run goes through admission and
# stores nothing. Prints "yes", or the server's refusal.
admits() {
  local out
  if out=$(kubectl --request-timeout=20s -n "$1" run "sev-probe-$RANDOM" --image="$2" --restart=Never --dry-run=server -o name 2>&1); then
    echo yes
  else
    printf '%s' "$out" | tr '\n' ' '
  fi
}
# admits_init IMAGE: the same question for a Pod in ledger whose container is
# allowed and whose init container uses IMAGE.
admits_init() {
  local out
  if out=$(kubectl --request-timeout=20s create --dry-run=server -o name -f - 2>&1 <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: sev-probe-init-$RANDOM
  namespace: ledger
spec:
  restartPolicy: Never
  initContainers:
    - name: first
      image: $1
  containers:
    - name: main
      image: registry.k8s.io/pause:3.10
EOF
  ); then
    echo yes
  else
    printf '%s' "$out" | tr '\n' ' '
  fi
}

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k apply -f manifests/10-phoenix-api.yaml -f manifests/20-phoenix-web.yaml >/dev/null || die "could not apply the workloads"
# The nonce on a Deployment lets check.sh tell the deployed object from a
# recreated look-alike; this is its only update, so metadata.generation is 2.
k -n "$NS" annotate deploy phoenix-api phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"
for d in phoenix-api phoenix-web; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 150)s" >/dev/null || die "$d did not roll out"
done
wait_log phoenix-web 'ok: answered by phoenix-api-' 30 || die "phoenix-web never got an answer"
# The starting state is that anything goes; make sure the probes check.sh
# uses see it that way (the default ServiceAccount has to exist first).
ok=""
for _ in $(seq 1 20); do
  ok=$(admits "$NS" docker.io/library/busybox:1.37)
  if [ "$ok" = "yes" ]; then break; fi
  sleep 2
done
[ "$ok" = "yes" ] || die "the API server already refuses an image from elsewhere in $NS: $ok"
mark "ledger runs two workloads and admits images from anywhere"

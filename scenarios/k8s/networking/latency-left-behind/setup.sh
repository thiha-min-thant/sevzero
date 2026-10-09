#!/usr/bin/env bash
# Builds the broken state for k8s/networking/latency-left-behind: installs the
# platform team's Chaos Mesh from the vendored manifests and their game-day
# runbook, deploys phoenix-api and phoenix-web, stamps their pods and the Service
# with the session nonce, then applies yesterday's game-day NetworkChaos (the
# one nobody gave a duration) and waits until phoenix-web reports every call as
# slow. Exits 1 with the cluster state on stderr when the symptom does not
# appear in time.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

# One wall-clock deadline for the whole script, 30 s inside sev's 5-minute cap,
# so that a slow step can never push a later wait past the point where sev
# would kill us without a diagnostic. Every wait gets min(its own cap, what is
# left), never less than 1 s.
DEADLINE=$(( $(date +%s) + 270 ))
budget() {
  local want=$1 left
  left=$(( DEADLINE - $(date +%s) ))
  if [ "$left" -lt 1 ]; then
    left=1
  fi
  if [ "$left" -lt "$want" ]; then
    echo "$left"
  else
    echo "$want"
  fi
}
# Plain API calls are bounded by --request-timeout; wait/rollout get --timeout.
k() { kubectl --request-timeout=60s "$@"; }
mark() { echo "setup: +$SECONDS""s $*"; }

# die prints the diagnosis and what explains the usual failures, with short
# request timeouts so that it cannot eat the deadline.
die() {
  echo "setup: $*" >&2
  kd() { kubectl --request-timeout=10s "$@"; }
  echo "--- chaos-mesh" >&2
  kd -n chaos-mesh get pods,jobs >&2 || true
  kd -n chaos-mesh get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  kd -n chaos-mesh describe pod -l app.kubernetes.io/component=controller-manager 2>/dev/null | tail -n 30 >&2 || true
  kd -n chaos-mesh logs deploy/chaos-controller-manager --tail=20 >&2 || true
  kd -n chaos-mesh logs job/chaos-mesh-webhook-certgen-patch --all-containers --tail=5 >&2 || true
  echo "--- ledger" >&2
  kd -n ledger get pods -o wide >&2 || true
  kd -n ledger logs deploy/phoenix-web --tail=5 >&2 || true
  echo "--- gameday" >&2
  kd -n gameday describe networkchaos gameday-api-delay 2>/dev/null | tail -n 40 >&2 || true
  exit 1
}

# 1. Namespaces first: the vendored chart render has no Namespace object. The
#    platform team's runbook goes into gameday with them; it must survive.
k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create the namespaces"
k apply -f manifests/05-gameday-runbook.yaml >/dev/null || die "could not create the game-day runbook"

# 2. Chaos Mesh v2.8.4, vendored. CRDs server-side (three of them are too big
#    for the client-side last-applied annotation), then the chart, then the
#    Job that issues the webhook certificate in-cluster.
mark "installing Chaos Mesh v2.8.4 from manifests/chaos-mesh/"
k apply --server-side --force-conflicts -f manifests/chaos-mesh/00-crd.yaml >/dev/null \
  || die "could not apply the Chaos Mesh CRDs"
kubectl wait --for=condition=Established crd --all --timeout="$(budget 90)s" >/dev/null \
  || die "the Chaos Mesh CRDs did not become Established"
k apply -f manifests/chaos-mesh/10-chaos-mesh.yaml >/dev/null \
  || die "could not apply the Chaos Mesh manifests"
k apply -f manifests/chaos-mesh/20-webhook-certs.yaml >/dev/null \
  || die "could not apply the webhook certificate Job"

# 3. The application goes in now rather than after the install: the node pulls
#    one image at a time, so its pulls overlap the wait for Chaos Mesh, and
#    nothing in it depends on Chaos Mesh (only the chaos object does).
mark "deploying phoenix-api and phoenix-web"
k apply -f manifests/10-phoenix-api.yaml -f manifests/20-phoenix-web.yaml >/dev/null \
  || die "could not apply the ledger manifests"

# 4. The webhook certificate Secret. The controller-manager pod was created a
#    moment before the Secret it mounts existed, and the kubelet retries a
#    failed mount with a backoff that doubles up to two minutes (and pulls the
#    image only after the mount). Once the Secret is there, a pod still Pending
#    is replaced: it never ran, nothing is lost, and the replacement mounts at
#    the first try and pulls at once.
kubectl -n chaos-mesh wait --for=condition=complete job/chaos-mesh-webhook-certgen-create --timeout="$(budget 120)s" >/dev/null \
  || die "the webhook certificate Secret was not created"
mark "webhook certificate issued"
k -n chaos-mesh delete pod -l app.kubernetes.io/component=controller-manager --field-selector=status.phase=Pending \
  --ignore-not-found --wait=false >/dev/null \
  || die "could not replace the controller-manager pod"

# 5. The patch Job copies the CA into the three webhook configurations. It is
#    applied only now, after the Secret exists, so it cannot fail on a missing
#    Secret and burn its backoff.
k apply -f manifests/chaos-mesh/21-webhook-certs-patch.yaml >/dev/null \
  || die "could not apply the webhook patch Job"
kubectl -n chaos-mesh wait --for=condition=complete job/chaos-mesh-webhook-certgen-patch --timeout="$(budget 120)s" >/dev/null \
  || die "the webhook configurations were not patched with the CA"
mark "webhook configurations patched"

# 6. The controller and the daemon (NetworkChaos needs the daemon: it installs
#    the delay inside the pod's network namespace), then the application.
kubectl -n chaos-mesh rollout status deploy/chaos-controller-manager --timeout="$(budget 180)s" >/dev/null \
  || die "chaos-controller-manager did not roll out"
kubectl -n chaos-mesh rollout status daemonset/chaos-daemon --timeout="$(budget 180)s" >/dev/null \
  || die "chaos-daemon did not roll out"
mark "Chaos Mesh is ready"
kubectl -n ledger rollout status deploy/phoenix-api --timeout="$(budget 120)s" >/dev/null \
  || die "phoenix-api did not roll out"
kubectl -n ledger rollout status deploy/phoenix-web --timeout="$(budget 60)s" >/dev/null \
  || die "phoenix-web did not roll out"

# The pods and the Service this session created carry the nonce; check.sh
# uses it to tell a recreated object from the original.
k -n ledger annotate pod -l app=phoenix-api --overwrite ledger.internal/instance="$SEV_NONCE" >/dev/null \
  || die "could not tag the phoenix-api pods"
k -n ledger annotate pod -l app=phoenix-web --overwrite ledger.internal/instance="$SEV_NONCE" >/dev/null \
  || die "could not tag the phoenix-web pods"
k -n ledger annotate service phoenix-api --overwrite ledger.internal/instance="$SEV_NONCE" >/dev/null \
  || die "could not tag the phoenix-api Service"

# 7. Yesterday's game day. The NetworkChaos goes through Chaos Mesh's admission
#    webhook; the controller has no readiness probe, so its webhook may still
#    be binding when rollout status returns. Retry for up to a minute.
mark "applying the game-day NetworkChaos"
applied=0
for _ in $(seq 1 12); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    break
  fi
  if k apply -f manifests/30-gameday-delay.yaml >/dev/null; then
    applied=1
    break
  fi
  sleep 5
done
[ "$applied" -eq 1 ] || die "the game-day NetworkChaos could not be created (is the Chaos Mesh webhook answering?)"

# 8. Wait for the symptom, not the tool: the newest three phoenix-web lines
#    must all be slow (or timed out). A slow loop turn takes about 9 s, so
#    three of them need roughly 30 s; bounded by the loop and the deadline.
for _ in $(seq 1 45); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    break
  fi
  if k -n ledger logs deploy/phoenix-web --tail=3 2>/dev/null \
    | awk '$2 == "slow" || $2 == "unreachable" { n++ } END { exit !(NR == 3 && n == 3) }'; then
    mark "phoenix-web reports every call as slow"
    exit 0
  fi
  sleep 3
done
die "phoenix-web never reported slow calls"

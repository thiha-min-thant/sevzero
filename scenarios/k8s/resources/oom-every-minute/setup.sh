#!/usr/bin/env bash
# Builds the broken state for k8s/resources/oom-every-minute: installs
# the platform team's Chaos Mesh from the vendored manifests, deploys
# phoenix-api and phoenix-web, then arms yesterday's game-day Schedule and waits
# until its memory stressor has really got the phoenix-api container OOMKilled.
# The symptom is the restart, not the install: setup fails with a diagnostic
# if no container was killed inside the budget.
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
# The install applies get 60 s (the CRD file is 3 MB); the small reads and the
# one apply of the polling loops get 10 s, so that an iteration started just
# before the deadline (two reads, a 2 s sleep) still ends inside the 30 s
# margin with time for die's diagnostic.
k() { kubectl --request-timeout=60s "$@"; }
kq() { kubectl --request-timeout=10s "$@"; }
mark() { echo "setup: +$SECONDS""s $*"; }

# die prints the diagnosis and what explains the usual failures (the controller
# pod stuck on its Secret mount, a certificate Job giving up, the webhook not
# answering). Its eight calls share the time left before sev's 300 s kill (the
# 30 s margin, less what the failed call itself consumed), between 1 and 10 s
# each, so the diagnostic is printed even when the API server stopped answering.
die() {
  echo "setup: $*" >&2
  local left per
  left=$(( DEADLINE + 25 - $(date +%s) ))
  per=$(( left / 8 ))
  if [ "$per" -lt 1 ]; then per=1; fi
  if [ "$per" -gt 10 ]; then per=10; fi
  kd() { kubectl --request-timeout="${per}s" "$@"; }
  echo "--- chaos-mesh" >&2
  kd -n chaos-mesh get pods,jobs >&2 || true
  kd -n chaos-mesh get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  kd -n chaos-mesh describe pod -l app.kubernetes.io/component=controller-manager 2>/dev/null | tail -n 30 >&2 || true
  kd -n chaos-mesh logs deploy/chaos-controller-manager --tail=20 >&2 || true
  kd -n chaos-mesh logs job/chaos-mesh-webhook-certgen-patch --all-containers --tail=5 >&2 || true
  echo "--- ledger" >&2
  kd -n ledger get deploy,pods >&2 || true
  echo "--- gameday" >&2
  kd -n gameday get schedule,stresschaos >&2 || true
  kd -n gameday describe schedule gameday-api-squeeze 2>/dev/null | tail -n 30 >&2 || true
  kd -n ledger describe pod -l app=phoenix-api 2>/dev/null | grep -A4 'Last State' >&2 || true
  exit 1
}

# The phoenix-api container's restart count and the reason it last died.
oom_state() {
  kq -n ledger get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.status.containerStatuses[0].restartCount}|{.status.containerStatuses[0].lastState.terminated.reason}{"\n"}{end}' 2>/dev/null | head -n 1
}

# 1. Namespaces first: the vendored chart render has no Namespace object.
k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create the namespaces"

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
#    nothing in it depends on Chaos Mesh (only the chaos object does). The
#    session nonce goes on the Deployments so that check can tell the deployed
#    objects from recreated look-alikes; this is their one and only update, so
#    their metadata.generation is 2 from here on.
mark "deploying phoenix-api and phoenix-web"
k apply -f manifests/10-phoenix-api.yaml -f manifests/20-phoenix-web.yaml >/dev/null \
  || die "could not apply the ledger manifests"
k -n ledger annotate deploy phoenix-api phoenix-web "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the ledger Deployments"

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

# 6. The controller and the daemon, then the application.
kubectl -n chaos-mesh rollout status deploy/chaos-controller-manager --timeout="$(budget 180)s" >/dev/null \
  || die "chaos-controller-manager did not roll out"
kubectl -n chaos-mesh rollout status daemonset/chaos-daemon --timeout="$(budget 180)s" >/dev/null \
  || die "chaos-daemon did not roll out"
mark "Chaos Mesh is ready"
kubectl -n ledger rollout status deploy/phoenix-api --timeout="$(budget 120)s" >/dev/null \
  || die "phoenix-api did not roll out"
kubectl -n ledger rollout status deploy/phoenix-web --timeout="$(budget 60)s" >/dev/null \
  || die "phoenix-web did not roll out"

# 7. Arm the game day. The Schedule goes through Chaos Mesh's admission
#    webhook (timeoutSeconds 5, failurePolicy Fail); the controller has no
#    readiness probe, so its webhook may still be binding when rollout status
#    returns. Retry for up to a minute.
mark "arming the game-day Schedule"
armed=0
for _ in $(seq 1 12); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    break
  fi
  if kq apply -f manifests/30-gameday-squeeze.yaml >/dev/null; then
    armed=1
    break
  fi
  sleep 5
done
[ "$armed" -eq 1 ] || die "could not create the Schedule (is the Chaos Mesh webhook answering?)"

# 8. Wait for the symptom. "@every 45s" fires 45 s after the Schedule's
#    creation; each run spawns a StressChaos child whose stressor takes more
#    memory than the limit leaves, with itself exempt from the OOM killer, so
#    the application process is the one killed and the container restarts.
#    Done when the container has restarted with reason OOMKilled and a child
#    exists; bounded by the loop and by the script deadline.
squeezed=0
state=""
for _ in $(seq 1 60); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    break
  fi
  state=$(oom_state || true)
  children=$(kq -n gameday get stresschaos -o name 2>/dev/null | grep -c . || true)
  case "$state" in
    0|*'|'|'') ;;
    *'|OOMKilled') if [ "$children" -ge 1 ]; then squeezed=1; break; fi ;;
  esac
  sleep 2
done
[ "$squeezed" -eq 1 ] || die "the Schedule never got the phoenix-api container OOMKilled (restarts|reason: ${state:-none})"

mark "the game-day Schedule is squeezing phoenix-api out of memory every 45 s"

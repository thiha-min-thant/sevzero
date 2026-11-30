#!/usr/bin/env bash
# Grades k8s/resources/oom-every-minute. Exit 0 pass, 1 fail.
# Passes only when nothing of Chaos Mesh's still aims at the ledger namespace
# and nothing is left in gameday, the platform team's Chaos Mesh is still
# installed and healthy, the ledger Deployments are exactly as deployed (the
# memory limit included: raising it hides the squeeze), and the phoenix-api
# pod survives a 60-second watch Ready with its restart count unchanged.
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"

APP_NS=ledger
GAME_NS=gameday
CM_NS=chaos-mesh
WATCH=60
KINDS="schedule podchaos networkchaos stresschaos timechaos"

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
# Every plain API call is bounded; wait gets its own --timeout.
k() { kubectl --request-timeout=20s "$@"; }

# 1. Nothing of Chaos Mesh's may still select ledger, in any namespace, and
#    nothing may remain in gameday. One kind at a time (a missing CRD then
#    blanks only its own kind and is reported in step 2), one line per object:
#    kind|namespace|name|deletionTimestamp|pause annotation|managed-by|namespaces
#    The last field concatenates every place a selector can sit (a plain
#    experiment: spec.selector, NetworkChaos also spec.target.selector; a
#    Schedule: spec.<type>.selector). kubectl prints a list as JSON, so
#    ["ledger"] is a direct hit, and an empty or missing list means "every
#    namespace", which includes ledger. A paused object still counts.
collect() {
  local kind
  for kind in $KINDS; do
    k get "$kind" -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"|"}{.metadata.name}{"|"}{.metadata.deletionTimestamp}{"|"}{.metadata.annotations.experiment\.chaos-mesh\.org/pause}{"|"}{.metadata.labels.managed-by}{"|"}{.spec.selector.namespaces}{.spec.target.selector.namespaces}{.spec.podChaos.selector.namespaces}{.spec.networkChaos.selector.namespaces}{.spec.networkChaos.target.selector.namespaces}{.spec.stressChaos.selector.namespaces}{.spec.timeChaos.selector.namespaces}{"\n"}{end}' 2>/dev/null \
      | sed "s/^/$kind|/"
  done
}
objects=$(collect)
# A child being garbage-collected right after its Schedule was deleted carries
# a deletionTimestamp for a few seconds while the controller clears its
# finalizer. Give such objects one chance to finish before calling them stuck.
if echo "$objects" | awk -F'|' '$4 != "" { found = 1 } END { exit !found }'; then
  sleep 5
  objects=$(collect)
fi
while IFS='|' read -r kind ns name deleting paused owner nss; do
  [ -n "$name" ] || continue
  hits_ledger=0
  case "$nss" in
    ''|*'[]'*|*'"ledger"'*) hits_ledger=1 ;;
  esac
  if [ -n "$deleting" ]; then
    say_fail "$kind $name in $ns still exists, stuck being deleted (its Chaos Mesh finalizer is pending): Chaos Mesh's controller is not clearing it, so reinstall/repair Chaos Mesh so it can be removed rather than stripping the finalizer"
  elif [ "$kind" = "schedule" ] && [ "$hits_ledger" -eq 1 ] && [ "$paused" = "true" ]; then
    say_fail "the schedule $name in $ns still exists (paused is not removed): drop the annotation and it squeezes again"
  elif [ "$kind" = "schedule" ] && [ "$hits_ledger" -eq 1 ]; then
    say_fail "the schedule $name in $ns still exists and spawns a new memory squeeze on ledger on every tick"
  elif [ "$hits_ledger" -eq 1 ] && [ -n "$owner" ]; then
    if echo "$objects" | awk -F'|' -v ns="$ns" -v o="$owner" '$1 == "schedule" && $2 == ns && $3 == o { found = 1 } END { exit !found }'; then
      say_fail "$kind $name in $ns still exists; it was spawned by schedule $owner, which respawns children for as long as it exists"
    else
      say_fail "$kind $name in $ns is an orphaned child of schedule $owner, which is already gone; it still aims at $APP_NS, so delete the child too"
    fi
  elif [ "$hits_ledger" -eq 1 ]; then
    say_fail "$kind $name in $ns still selects pods in $APP_NS"
  elif [ "$ns" = "$GAME_NS" ]; then
    say_fail "$kind $name still exists in $GAME_NS; the game day is over and nothing of it may remain"
  fi
done <<EOT
$objects
EOT

# 2. The platform team's Chaos Mesh is still installed and healthy, with its
#    admission webhook wired up, and their namespace is the one they created.
#    Uninstalling or scaling it down is not the fix.
for crd in schedules podchaos networkchaos stresschaos timechaos; do
  if ! k get crd "$crd.chaos-mesh.org" -o name >/dev/null 2>&1; then
    say_fail "CRD $crd.chaos-mesh.org is missing; the platform team's Chaos Mesh must stay installed (uninstalling it is not the fix)"
  fi
done
avail=$(k -n "$CM_NS" get deploy chaos-controller-manager -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
if [ "${avail:-0}" -lt 1 ]; then
  say_fail "deploy/chaos-controller-manager in $CM_NS has no available replica; Chaos Mesh must stay installed and healthy"
fi
ready=$(k -n "$CM_NS" get daemonset chaos-daemon -o jsonpath='{.status.numberReady}' 2>/dev/null)
if [ "${ready:-0}" -lt 1 ]; then
  say_fail "daemonset/chaos-daemon in $CM_NS has no ready pod; Chaos Mesh must stay installed and healthy"
fi
# The three webhook configurations the install renders, each with the CA the
# certificate Job wrote into it: without them anyone could create chaos in any
# namespace unchecked and Schedules would get no defaults, so the next game day
# could not be run safely.
for hook in mutatingwebhookconfiguration/chaos-mesh-mutation validatingwebhookconfiguration/chaos-mesh-validation validatingwebhookconfiguration/chaos-mesh-validation-auth; do
  ca=$(k get "$hook" -o jsonpath='{.webhooks[*].clientConfig.caBundle}' 2>/dev/null)
  if [ -z "$ca" ]; then
    say_fail "$hook is missing or has no caBundle; Chaos Mesh's admission webhook is part of the platform team's install and must stay"
  fi
done
# The gameday namespace must be the platform team's own, not a fresh one made
# after deleting theirs: setup created it before the phoenix-api Deployment, so
# its creationTimestamp cannot be later (RFC 3339 UTC strings compare as text),
# and it carries their owner label. The Deployment's own timestamp is pinned in
# step 3, so the pair cannot be recreated together either.
api_created=$(k -n "$APP_NS" get deploy phoenix-api -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)
ns_line=$(k get namespace "$GAME_NS" -o jsonpath='{.status.phase}{"|"}{.metadata.labels.owner}{"|"}{.metadata.creationTimestamp}' 2>/dev/null)
IFS='|' read -r phase ns_owner ns_created <<EOT
$ns_line
EOT
if [ "$phase" != "Active" ]; then
  say_fail "namespace $GAME_NS is gone or terminating; it belongs to the platform team: remove the leftover object, not the namespace"
elif [ "$ns_owner" != "platform" ] || { [ -n "$api_created" ] && [[ "$ns_created" > "$api_created" ]]; }; then
  say_fail "namespace $GAME_NS was deleted and recreated (it is newer than the ledger Deployments or lost its owner=platform label); it belongs to the platform team: remove the leftover object, not the namespace"
fi

# 3. The ledger Deployments are exactly as deployed: image, replicas, pod
#    template labels, the very objects setup created, and not edited since.
#    "The very objects" rests on two facts: the session nonce setup put on them
#    (readable, so replayable) paired with one the trainee cannot forge: setup
#    applied the certificate patch Job in chaos-mesh only after the ledger
#    manifests, so a Deployment created later than that Job is a recreation.
#    metadata.generation counts spec and annotation updates: 1 at creation, 2
#    after setup tagged the object (the controller's own revision annotation
#    goes through the status subresource and does not count), so anything
#    higher is an edit, a rollout restart or a new annotation.
job_created=$(k -n "$CM_NS" get job chaos-mesh-webhook-certgen-patch -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)
if [ -z "$job_created" ]; then
  say_fail "job/chaos-mesh-webhook-certgen-patch in $CM_NS is missing; the platform team's Chaos Mesh install is not yours to tidy up"
fi
check_deploy() {
  local name=$1 want_image=$2 want_replicas=$3 want_labels=$4 want_limit=$5
  local line image replicas labels nonce generation created limit specific=0
  line=$(k -n "$APP_NS" get deploy "$name" -o jsonpath='{.spec.template.spec.containers[*].image}{"|"}{.spec.replicas}{"|"}{.spec.template.metadata.labels}{"|"}{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.metadata.creationTimestamp}{"|"}{.spec.template.spec.containers[0].resources.limits.memory}' 2>/dev/null)
  if [ -z "$line" ]; then
    say_fail "Deployment $name is missing from $APP_NS; the ledger Deployments were not to be touched"
    return
  fi
  IFS='|' read -r image replicas labels nonce generation created limit <<EOT
$line
EOT
  if [ "$limit" != "$want_limit" ]; then
    say_fail "Deployment $name now has a memory limit of ${limit:-none} (deployed: $want_limit); raising the limit hides the squeeze instead of removing it"
    specific=1
  fi
  if [ "$image" != "$want_image" ]; then
    say_fail "Deployment $name now runs image '$image' (deployed: $want_image); the ledger Deployments were not to be edited"
    specific=1
  fi
  if [ "$replicas" != "$want_replicas" ]; then
    say_fail "Deployment $name has ${replicas:-0} replicas (deployed: $want_replicas); scaling it is not the fix"
    specific=1
  fi
  if [ "$labels" != "$want_labels" ]; then
    say_fail "Deployment $name pod labels are now $labels (deployed: $want_labels); relabelling is not the fix"
    specific=1
  fi
  if [ "$nonce" != "$SEV_NONCE" ] || { [ -n "$job_created" ] && [[ "$created" > "$job_created" ]]; }; then
    say_fail "Deployment $name is not the object that was deployed (it was deleted and recreated); the ledger Deployments were not to be touched"
    specific=1
  fi
  if [ "$specific" -eq 0 ] && [ "$generation" != "2" ]; then
    say_fail "Deployment $name was edited after it was deployed (generation ${generation:-unset}, deployed: 2); the ledger Deployments were not to be edited"
  fi
}
check_deploy phoenix-api registry.k8s.io/e2e-test-images/agnhost:2.57 1 '{"app":"phoenix-api","tier":"backend"}' 128Mi
check_deploy phoenix-web quay.io/curl/curl:8.22.0 1 '{"app":"phoenix-web"}' 64Mi

# 4. The symptom is gone: the one phoenix-api pod is still the same pod after
#    a 60-second watch, its restart count did not move, and it is Ready. The
#    watch is polled every 5 s so a restart ends it early. A Deployment never
#    has zero pods, so an empty sample is an API hiccup and is taken once more.
snapshot() {
  k -n "$APP_NS" get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.metadata.uid}{"/"}{.status.containerStatuses[0].restartCount}{"\n"}{end}' 2>/dev/null | sort | tr '\n' ' '
}
before=$(snapshot)
after=$before
if [ -z "$before" ]; then
  say_fail "no phoenix-api pod exists in $APP_NS"
else
  for _ in $(seq 1 $(( WATCH / 5 ))); do
    sleep 5
    after=$(snapshot)
    if [ -z "$after" ]; then
      sleep 1
      after=$(snapshot)
    fi
    if [ "$after" != "$before" ]; then
      break
    fi
  done
  if [ "$after" != "$before" ]; then
    say_fail "the phoenix-api container restarted or the pod was replaced during the ${WATCH}s check window (before: $before; after: $after); something still squeezes it"
    k -n "$APP_NS" describe pod -l app=phoenix-api 2>/dev/null | grep -A4 'Last State' || true
  else
    count=$(echo "$after" | wc -w | tr -d ' ')
    if [ "$count" != "1" ]; then
      say_fail "expected 1 phoenix-api pod, found $count"
    fi
    if ! kubectl -n "$APP_NS" wait --for=condition=Ready pod -l app=phoenix-api --timeout=30s >/dev/null 2>&1; then
      say_fail "the phoenix-api pod is not Ready"
      k -n "$APP_NS" get pods -l app=phoenix-api 2>/dev/null || true
    fi
  fi
fi

# phoenix-web must still get answers through the Service (collateral intact).
if ! k -n "$APP_NS" logs deploy/phoenix-web --tail=5 2>/dev/null | grep ' ok$' >/dev/null; then
  say_fail "phoenix-web has not logged an ok call to phoenix-api in its last 5 lines"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: nothing aims at ledger any more, Chaos Mesh is healthy, the limit is as deployed, and phoenix-api ran ${WATCH}s without a restart"

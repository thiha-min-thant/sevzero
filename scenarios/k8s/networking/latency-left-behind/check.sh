#!/usr/bin/env bash
# Grades k8s/networking/latency-left-behind. Exit 0 pass, 1 fail.
# Passes only when no chaos experiment can still reach namespace ledger (a
# paused or half-deleted one counts), nothing of the injection is left in the
# phoenix-api pod, Chaos Mesh and the platform team's game-day namespace are
# still there and healthy, the two ledger Deployments, the phoenix-api Service
# and their pods are exactly as deployed, and phoenix-web gets fast answers
# again. Read-only: nothing here changes the cluster (the two kubectl exec
# calls only list a queue and time one request), so run it as often as you
# like.
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"

NS=ledger
GAMEDAY=gameday
RUNBOOK=gameday-runbook
CHAOS_NS=chaos-mesh
PAUSE=experiment.chaos-mesh.org/pause
API_URL=http://phoenix-api.ledger.svc.cluster.local:8080/hostname

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# kc bounds every request. The two exec calls wait at most 10 s for a pod and
# run commands that bound themselves (tc returns at once, curl has
# --max-time); the one polling loop is counted.
kc() { kubectl --request-timeout=30s "$@"; }

# ---- 1. No experiment may still select ledger, and gameday keeps only its own. ----
# list_chaos prints one line per object of a kind, in every namespace:
#   namespace/name|paused|deletionTimestamp|selector namespaces|selector pods
# A Schedule keeps its chaos spec under its type key (spec.networkChaos, ...),
# so its selector is reached through a wildcard.
list_chaos() {
  local kind=$1 spec=$2 tpl
  tpl='{range .items[*]}{.metadata.namespace}/{.metadata.name}|{.metadata.annotations.experiment\.chaos-mesh\.org/pause}|{.metadata.deletionTimestamp}|{'"$spec"'.selector.namespaces[*]}|{'"$spec"'.selector.pods}{"\n"}{end}'
  kc get "$kind" --all-namespaces -o jsonpath="$tpl" 2>/dev/null
}

for kind in networkchaos podchaos stresschaos timechaos schedules; do
  spec=.spec
  label=$kind
  if [ "$kind" = schedules ]; then
    spec='.spec.*'
    label=schedule
  fi
  while IFS='|' read -r obj paused deleting namespaces pods; do
    [ -n "$obj" ] || continue
    where=""
    case "$obj" in
      "$GAMEDAY"/*) where="is still in namespace $GAMEDAY" ;;
    esac
    if [ -z "$where" ]; then
      case " $namespaces " in
        *" $NS "*) where="selects pods in namespace $NS" ;;
      esac
    fi
    if [ -z "$where" ] && printf '%s' "$pods" | grep "\"$NS\"" >/dev/null; then
      where="names pods in namespace $NS"
    fi
    if [ -z "$where" ] && [ -z "$namespaces" ] && [ -z "$pods" ]; then
      where="has no namespace limit, so it can reach namespace $NS"
    fi
    [ -n "$where" ] || continue
    if [ "$paused" = "true" ]; then
      say_fail "$label $obj $where and is merely paused ($PAUSE=true); a paused experiment is a loaded game day, delete it"
    elif [ -n "$deleting" ]; then
      say_fail "$label $obj $where and is being deleted (Terminating); if it stays that way, its finalizer is waiting for the Chaos Mesh controller: make sure deploy/chaos-controller-manager in $CHAOS_NS is running, do not strip the finalizer"
    else
      say_fail "$label $obj $where; remove the experiment (do not pause it)"
    fi
  done <<< "$(list_chaos "$kind" "$spec")"
done

# The game-day namespace is the platform team's, runbook included: the
# experiment goes, the namespace and the rest of what is in it stay.
phase=$(kc get namespace "$GAMEDAY" -o jsonpath='{.status.phase}' 2>/dev/null)
if [ "$phase" != "Active" ]; then
  say_fail "namespace $GAMEDAY is ${phase:-gone}; it is the platform team's game-day namespace: remove the experiment, not the namespace it lives in"
elif ! kc -n "$GAMEDAY" get configmap "$RUNBOOK" -o name >/dev/null 2>&1; then
  say_fail "the platform team's ConfigMap $GAMEDAY/$RUNBOOK is gone; only the experiment was to be removed, nothing else in that namespace"
fi

# ---- 2. The injection itself is gone from the pods, not only its object. ----
# Chaos Mesh records what it applied to a pod in a PodNetworkChaos named after
# the pod; a clean delete empties it and the daemon flushes the pod's queues.
# Stripping the finalizer, or deleting with the controller gone, leaves the
# rules in both places. Every rule names the experiment it came from.
while IFS='|' read -r pnc sources; do
  [ -n "$pnc" ] || continue
  sources=$(printf '%s\n' "$sources" | tr ' ' '\n' | grep . | sort -u | tr '\n' ' ')
  [ -n "$sources" ] || continue
  say_fail "the pod $NS/$pnc still carries network rules from ${sources% } (see PodNetworkChaos $NS/$pnc); the experiment was not cleanly removed: let Chaos Mesh recover it, never strip finalizers"
done <<< "$(kc -n "$NS" get podnetworkchaos -o jsonpath='{range .items[*]}{.metadata.name}|{.spec.tcs[*].source} {.spec.iptables[*].source} {.spec.ipsets[*].source}{"\n"}{end}' 2>/dev/null)"

# The pod's own view, independent of any bookkeeping: its queue disciplines.
# Listing them needs no privilege (agnhost ships iproute2). A netem (delay,
# loss, ...) or tbf (bandwidth) qdisc means its packets are still shaped.
qdisc=""
listed=0
for _ in 1 2 3; do
  if qdisc=$(kc -n "$NS" exec --pod-running-timeout=10s deploy/phoenix-api -- tc qdisc show 2>/dev/null); then
    listed=1
    break
  fi
  sleep 2
done
if [ "$listed" -ne 1 ]; then
  say_fail "could not list the queue disciplines inside the phoenix-api pod (kubectl -n $NS exec deploy/phoenix-api -- tc qdisc show failed); the pod must be Running"
elif printf '%s\n' "$qdisc" | grep -E 'netem|tbf' >/dev/null; then
  say_fail "packets leaving the phoenix-api pod are still shaped; tc qdisc show inside it says: $(printf '%s\n' "$qdisc" | grep -E 'netem|tbf' | head -n 1 | tr -s ' '); the delay was hidden, not removed"
fi

# ---- 3. Chaos Mesh stays installed and healthy: the platform team owns it. ----
avail=$(kc -n "$CHAOS_NS" get deploy chaos-controller-manager -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
if [ "${avail:-0}" -lt 1 ]; then
  say_fail "Chaos Mesh is not healthy: deploy/chaos-controller-manager in $CHAOS_NS has ${avail:-0} available replicas; the platform team needs it, so restore it rather than remove it"
fi
ready=$(kc -n "$CHAOS_NS" get daemonset chaos-daemon -o jsonpath='{.status.numberReady}' 2>/dev/null)
if [ "${ready:-0}" -lt 1 ]; then
  say_fail "Chaos Mesh is not healthy: daemonset/chaos-daemon in $CHAOS_NS has ${ready:-0} ready pods; restore it"
fi
crds=0
for crd in networkchaos podchaos stresschaos timechaos schedules podnetworkchaos; do
  if kc get crd "$crd.chaos-mesh.org" -o name >/dev/null 2>&1; then
    crds=$((crds + 1))
  fi
done
if [ "$crds" -ne 6 ]; then
  say_fail "the Chaos Mesh CustomResourceDefinitions are incomplete ($crds of 6 present); Chaos Mesh must stay installed"
fi

# ---- 4. The ledger Deployments, the Service and the pods are as deployed. ----
# The expected values come from the manifests on disk through a client-side
# dry run (nothing reaches the cluster); the live values from the cluster.
# Both go through the same printer, one field per line.
FIELDS='{.spec.replicas}{"\n"}{.spec.template.metadata.labels}{"\n"}{.spec.template.spec.containers[*].name}{"\n"}{.spec.template.spec.containers[0].image}{"\n"}{.spec.template.spec.containers[0].command}{"\n"}{.spec.template.spec.containers[0].args}{"\n"}{.spec.template.metadata.annotations.kubectl\.kubernetes\.io/restartedAt}{"\n"}{.metadata.generation}'
field() { printf '%s\n' "$1" | sed -n "${2}p"; }

check_deploy() {
  local name=$1 manifest=$2 want got touched=0
  if ! kc -n "$NS" get deploy "$name" -o name >/dev/null 2>&1; then
    say_fail "Deployment $name is gone from namespace $NS; it must stay as deployed"
    return
  fi
  want=$(kc create --dry-run=client --validate=false -f "$SEV_SCENARIO_DIR/manifests/$manifest" -o jsonpath="$FIELDS" 2>/dev/null)
  if [ -z "$want" ]; then
    echo "check could not run: kubectl create --dry-run=client could not read $SEV_SCENARIO_DIR/manifests/$manifest, so the deployed state cannot be compared; try again" >&2
    exit 2
  fi
  got=$(kc -n "$NS" get deploy "$name" -o jsonpath="$FIELDS" 2>/dev/null)
  if [ "$(field "$got" 1)" != "$(field "$want" 1)" ]; then
    say_fail "$name is scaled to $(field "$got" 1) replicas (deployed with $(field "$want" 1)); the ledger Deployments must not be scaled"
    touched=1
  fi
  if [ "$(field "$got" 2)" != "$(field "$want" 2)" ]; then
    say_fail "$name's pod template labels were changed (now $(field "$got" 2), deployed $(field "$want" 2)); the ledger Deployments must stay as deployed"
    touched=1
  fi
  if [ "$(field "$got" 3)" != "$(field "$want" 3)" ]; then
    say_fail "$name's containers were changed (now: $(field "$got" 3); deployed: $(field "$want" 3)); the ledger Deployments must stay as deployed"
    touched=1
  fi
  if [ "$(field "$got" 4)" != "$(field "$want" 4)" ]; then
    say_fail "$name's image was changed to $(field "$got" 4) (deployed $(field "$want" 4)); the ledger Deployments must stay as deployed"
    touched=1
  fi
  if [ "$(field "$got" 5)" != "$(field "$want" 5)" ] || [ "$(field "$got" 6)" != "$(field "$want" 6)" ]; then
    say_fail "$name's container command or arguments were changed; the application must not be altered to hide the latency (its timeout and threshold stay as deployed)"
    touched=1
  fi
  if [ -n "$(field "$got" 7)" ]; then
    say_fail "$name was restarted with kubectl rollout restart (at $(field "$got" 7)); the ledger Deployments must not be restarted"
    touched=1
  fi
  if [ "$touched" -eq 0 ] && [ "$(field "$got" 8)" != "1" ]; then
    say_fail "Deployment $name was modified after deploy (generation $(field "$got" 8), expected 1); the ledger Deployments must stay exactly as deployed"
  fi
}
check_deploy phoenix-api 10-phoenix-api.yaml
check_deploy phoenix-web 20-phoenix-web.yaml

# The Service the same way, one |-separated line per object; the manifest
# file also holds the Deployment, so the Service's line is picked by kind.
SVC_FIELDS='{.kind}|{.spec.type}|{.spec.selector}|{.spec.ports[*].port}|{.spec.ports[*].targetPort}|{.metadata.annotations.ledger\.internal/instance}{"\n"}'
svc_field() { printf '%s\n' "$1" | cut -d'|' -f"$2"; }
want=$(kc create --dry-run=client --validate=false -f "$SEV_SCENARIO_DIR/manifests/10-phoenix-api.yaml" -o jsonpath="$SVC_FIELDS" 2>/dev/null | grep '^Service|')
if [ -z "$want" ]; then
  echo "check could not run: kubectl create --dry-run=client could not read $SEV_SCENARIO_DIR/manifests/10-phoenix-api.yaml, so the deployed Service cannot be compared; try again" >&2
  exit 2
fi
got=$(kc -n "$NS" get service phoenix-api -o jsonpath="$SVC_FIELDS" 2>/dev/null)
if [ -z "$got" ]; then
  say_fail "Service phoenix-api is gone from namespace $NS; it must stay as deployed"
else
  if [ "$(svc_field "$got" 2)" != "ClusterIP" ]; then
    say_fail "Service phoenix-api is now of type $(svc_field "$got" 2); it must stay the ClusterIP Service it was deployed as"
  fi
  if [ "$(svc_field "$got" 3)" != "$(svc_field "$want" 3)" ]; then
    say_fail "Service phoenix-api's selector was changed (now $(svc_field "$got" 3), deployed $(svc_field "$want" 3)); the Service must keep pointing at the phoenix-api pod, not at something faster"
  fi
  if [ "$(svc_field "$got" 4)" != "$(svc_field "$want" 4)" ] || [ "$(svc_field "$got" 5)" != "$(svc_field "$want" 5)" ]; then
    say_fail "Service phoenix-api's ports were changed (now $(svc_field "$got" 4) to $(svc_field "$got" 5), deployed $(svc_field "$want" 4) to $(svc_field "$want" 5)); the Service must stay as deployed"
  fi
  if [ "$(svc_field "$got" 6)" != "$SEV_NONCE" ]; then
    say_fail "Service phoenix-api is not the one this session deployed (it was deleted and recreated); the Service must stay as deployed"
  fi
fi

# The pods setup started carry the session nonce; a recreated pod does not.
# The stamp alone could be read (kubectl get pod -o yaml) and copied onto a
# fast twin, so it is paired with two facts nobody can forge from outside:
# exactly one Running pod per app (each Deployment is pinned to one replica
# and any change to it fails above) and that pod owned by a ReplicaSet of its
# Deployment. A twin makes two running pods; deleting the original makes the
# ReplicaSet create one without the stamp; either way there is a FAIL line.
# check_pods leaves the names of the running pods in $running.
running=""
check_pods() {
  local app=$1 name stamp owner count=0
  running=""
  while IFS='|' read -r name stamp owner; do
    [ -n "$name" ] || continue
    count=$((count + 1))
    running="$running $name"
    if [ "$stamp" != "$SEV_NONCE" ]; then
      say_fail "the $app pod $name is not the one this session deployed (it was deleted or restarted); the ledger pods must not be recreated"
    fi
    owner=${owner#/}
    case "$owner" in
      "ReplicaSet/$app-"*) ;;
      *) say_fail "the $app pod $name is not managed by the $app Deployment (owner: ${owner:-none}); a hand-made pod is not a fix, remove it" ;;
    esac
  done <<< "$(kc -n "$NS" get pods -l app="$app" --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.name}|{.metadata.annotations.ledger\.internal/instance}|{.metadata.ownerReferences[?(@.controller==true)].kind}/{.metadata.ownerReferences[?(@.controller==true)].name}{"\n"}{end}' 2>/dev/null)"
  if [ "$count" -eq 0 ]; then
    say_fail "no running $app pod in namespace $NS"
  elif [ "$count" -ne 1 ]; then
    say_fail "there are $count running $app pods in namespace $NS, deployed with one; extra or replacement pods are not a fix (a pod being deleted counts until it is gone), remove what was added"
  fi
}
check_pods phoenix-api
api_pods=$running
check_pods phoenix-web

# And the Service must really deliver to that pod: its EndpointSlice lists
# the pod as a ready endpoint.
endpoints=$(kc -n "$NS" get endpointslices -l kubernetes.io/service-name=phoenix-api -o jsonpath='{.items[*].endpoints[?(@.conditions.ready==true)].targetRef.name}' 2>/dev/null)
for pod in $api_pods; do
  case " $endpoints " in
    *" $pod "*) ;;
    *) say_fail "Service phoenix-api has no ready endpoint for the phoenix-api pod $pod (ready endpoints: ${endpoints:-none}); the Service must keep delivering to the phoenix-api pod" ;;
  esac
done

# ---- 5. The symptom is gone: three fast answers in a row, then one we time. ----
# phoenix-web logs every 5 s, so three fresh lines take about 15 s once the
# delay is lifted; poll for up to 60 s.
fast=0
for _ in $(seq 1 20); do
  if kc -n "$NS" logs deploy/phoenix-web --tail=3 2>/dev/null \
    | awk '$2 == "ok" && $3 + 0 < 1000 { n++ } END { exit !(NR == 3 && n == 3) }'; then
    fast=1
    break
  fi
  sleep 3
done
if [ "$fast" -ne 1 ]; then
  say_fail "phoenix-web still does not get three fast answers in a row from phoenix-api; its newest lines:"
  kc -n "$NS" logs deploy/phoenix-web --tail=3 2>/dev/null || true
else
  # The log is written by a container anyone can exec into, so time one
  # request ourselves from inside phoenix-web. One answered request under a
  # second is proof (a shaped path cannot produce one); three tries absorb a
  # blip. curl prints its timing even when nothing answered, so the status
  # code is required too: a refused connection is fast but not an answer.
  code=""
  ms=""
  good=0
  for _ in 1 2 3; do
    out=$(kc -n "$NS" exec --pod-running-timeout=10s deploy/phoenix-web -- curl -s -o /dev/null -w '%{http_code} %{time_total}' --max-time 5 "$API_URL" 2>/dev/null) || true
    code=$(printf '%s\n' "$out" | awk '$2 ~ /^[0-9]+(\.[0-9]+)?$/ { print $1 }')
    ms=$(printf '%s\n' "$out" | awk '$2 ~ /^[0-9]+(\.[0-9]+)?$/ { printf "%d", $2 * 1000 }')
    if [ -n "$ms" ] && [ "$code" = "200" ] && [ "$ms" -lt 1000 ]; then
      good=1
      break
    fi
    sleep 2
  done
  if [ "$good" -eq 1 ]; then
    :
  elif [ -z "$ms" ]; then
    say_fail "could not time a request from inside phoenix-web (kubectl -n $NS exec deploy/phoenix-web -- curl ... failed); the pod must be Running"
  elif [ "$code" != "200" ]; then
    say_fail "a request from inside phoenix-web to phoenix-api got no answer when tried now (HTTP ${code} after ${ms} ms), whatever the log says"
  else
    say_fail "a request from inside phoenix-web to phoenix-api takes ${ms} ms when timed now, whatever the log says; the delay is not gone"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the game-day experiment and its delay are gone, Chaos Mesh and the game-day namespace are still there, the ledger Deployments, Service and pods are untouched and phoenix-web is fast again"

#!/usr/bin/env bash
# Grades k8s/workloads/blue-to-green. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - relabelling, scaling, editing or deleting blue instead of adding green
#   - a selector without the version (both colours answer)
#   - deleting and recreating the Service (calls fail in between, and the
#     object is not the deployed one)
#   - switching before green is ready, or to a green without the probe
#   - a green whose selector also matches blue's pods
#   - deleting phoenix-web's pod to start its log afresh
#   - waiting for failed calls to scroll away (the caller's whole log is read)
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
NS=ledger
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
# untouched DEPLOY NAMESPACE REPLICAS: the Deployment is the one setup
# deployed (nonce), has not been edited since (generation 2) and still asks
# for the replicas it was deployed with.
untouched() {
  local name=$1 ns=$2 want=$3 line nonce generation replicas
  line=$(k -n "$ns" get deploy "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}' 2>/dev/null)
  IFS='|' read -r nonce generation replicas <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "Deployment $name in $ns is not the one that was deployed (recreated or missing); it was not to be touched"
  elif [ "$generation" != "2" ]; then
    say_fail "Deployment $name in $ns was edited after it was deployed (generation ${generation:-unset}); it was not to be changed"
  elif [ "$replicas" != "$want" ]; then
    say_fail "Deployment $name in $ns was scaled to ${replicas:-0} replicas; it runs $want"
  fi
}

: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR" || exit 2
# from_manifest FILE JSONPATH: a field of an object as its manifest has it,
# read with a client-side dry run (nothing is created).
from_manifest() {
  kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null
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
# caller_pod: the name of phoenix-web's pod, if it is the one setup recorded
# (a hash of its UID with the nonce, on the namespace), is not being deleted
# and its container has never restarted. Only that pod's log is the record
# of every call since the scenario started; a replacement's log starts
# clean. Prints nothing otherwise.
caller_pod() {
  local lines mark uid deleted restarts name
  lines=$(k -n "$NS" get pods -l app=phoenix-web -o jsonpath='{range .items[*]}{.metadata.uid}{"|"}{.metadata.deletionTimestamp}{"|"}{.status.containerStatuses[0].restartCount}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null)
  mark=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/caller}' 2>/dev/null)
  while IFS='|' read -r uid deleted restarts name; do
    if [ -n "$uid" ] && [ -n "$mark" ] && [ -z "$deleted" ] && [ "$restarts" = "0" ] \
      && [ "$(sha256_of "$SEV_NONCE:$uid")" = "$mark" ]; then
      printf '%s' "$name"
      return
    fi
  done <<EOT
$lines
EOT
}
# missed_calls POD WHAT: one FAIL line if the pod's log, read whole, holds a
# failed call. The log starts with the caller's first answer and nothing in
# it is forgiven with time, so this is every call since the scenario started.
missed_calls() {
  local record missed
  record=$(k -n "$NS" logs "$1" 2>/dev/null)
  if [ -z "$record" ]; then
    say_fail "could not read phoenix-web's log (kubectl -n $NS logs $1); run the check again"
    return
  fi
  missed=$(printf '%s\n' "$record" | grep 'unreachable')
  if [ -n "$missed" ]; then
    say_fail "phoenix-web logged $(printf '%s\n' "$missed" | grep -c .) failed calls since the scenario started, from $(printf '%s\n' "$missed" | sed -n '1p' | cut -d' ' -f1) to $(printf '%s\n' "$missed" | tail -n 1 | cut -d' ' -f1): $2. Its log is the record and keeps them: stop the scenario and start it again to do it without a gap"
  fi
}

C='{.spec.template.spec.containers[0]'

untouched phoenix-web "$NS" 1
CALLER=$(caller_pod)
if [ -z "$CALLER" ]; then
  say_fail "phoenix-web's pod is not the one that has been calling since the scenario started (deleted, or its container restarted), so its log no longer covers your change. phoenix-web was not to be touched: stop the scenario and start it again"
fi
untouched phoenix-api-blue "$NS" 2
blue_ready=$(k -n "$NS" get deploy phoenix-api-blue -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
if [ "${blue_ready:-0}" != "2" ]; then
  say_fail "blue has ${blue_ready:-0} of 2 pods available; it has to keep running for a way back"
fi

# Green: its own pods, the same container.
line=$(k -n "$NS" get deploy phoenix-api-green -o jsonpath='{.spec.replicas}{"|"}{.spec.selector}{"|"}{.spec.template.metadata.labels.app}{"|"}{.spec.template.metadata.labels.version}{"|"}{.spec.template.spec.containers[*].image}{"|"}'"$C"'.readinessProbe.httpGet.path}{"|"}'"$C"'.readinessProbe.httpGet.port}{"|"}{.status.availableReplicas}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no Deployment phoenix-api-green in $NS"
else
  IFS='|' read -r replicas selects app version image probe_path probe_port available <<EOT
$line
EOT
  if [ "$replicas" != "2" ]; then
    say_fail "phoenix-api-green asks for ${replicas:-0} replicas, not 2"
  fi
  if [ "$app" != "phoenix-api" ] || [ "$version" != "green" ]; then
    say_fail "green's pods are labelled app=${app:-unset}, version=${version:-unset}; asked for: app=phoenix-api, version=green"
  fi
  # matchLabels or matchExpressions: either way the selector has to name the
  # version, or it is not green's own.
  case "$selects" in
    *version*green*) ;;
    *) say_fail "green's selector ($selects) does not ask for version=green, so it is not its own selector: with app alone it would also claim blue's pods" ;;
  esac
  reference=$(from_manifest manifests/10-phoenix-api-blue.yaml "$C"'.image}{"|"}'"$C"'.args}{"|"}'"$C"'.ports[0].containerPort}')
  if [ -z "$reference" ]; then
    echo "check: could not read blue's container from the manifest" >&2
    exit 2
  fi
  live=$(k -n "$NS" get deploy phoenix-api-green -o jsonpath="$C"'.image}{"|"}'"$C"'.args}{"|"}'"$C"'.ports[0].containerPort}' 2>/dev/null)
  if [ "$live" != "$reference" ] || [ "$image" != "${reference%%|*}" ]; then
    say_fail "green's container differs from blue's in image, arguments or port (green: ${live:-nothing})"
  fi
  if [ "$probe_path" != "/healthz" ] || [ "$probe_port" != "8080" ]; then
    say_fail "green has no readiness probe like blue's (GET /healthz on 8080): the Service would send to pods that are not listening yet"
  fi
  if [ "${available:-0}" != "2" ]; then
    say_fail "green has ${available:-0} of 2 pods available"
  fi
fi

# The Service: the deployed object, now selecting green only.
line=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.creationTimestamp}{"|"}{.spec.selector}{"|"}{.spec.ports[0].port}{"|"}{.spec.ports[0].targetPort}' 2>/dev/null)
IFS='|' read -r nonce created selector port target <<EOT
$line
EOT
web_created=$(k -n "$NS" get deploy phoenix-web -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)
# Creation times are RFC 3339 in UTC, so they sort as strings. The Service
# was created before its caller; one created after it is a replacement.
if [ "$nonce" != "$SEV_NONCE" ] || [ -z "$created" ] || [ "$created" \> "$web_created" ]; then
  say_fail "Service phoenix-api is not the one that was deployed (recreated or missing); change its selector in place"
else
  if [ "$selector" != '{"app":"phoenix-api","version":"green"}' ]; then
    say_fail "the Service selects ${selector:-nothing}; to send to green only it has to select app=phoenix-api and version=green, and nothing else"
  fi
  if [ "$port" != "8080" ] || [ "$target" != "8080" ]; then
    say_fail "the Service's port was changed (port ${port:-unset}, targetPort ${target:-unset}); it stays 8080 to 8080"
  fi
fi

# It behaves: green answers every call now. Whether a call was missed on
# the way is the record's verdict, below.
if [ "$fail" -eq 0 ]; then
  ok=0
  recent=""
  for _ in 1 2 3 4 5; do
    recent=$(k -n "$NS" logs "$CALLER" --tail=5 2>/dev/null)
    greens=$(printf '%s\n' "$recent" | grep -c 'ok: answered by phoenix-api-green-')
    if [ "$greens" -eq 5 ]; then ok=1; break; fi
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    say_fail "phoenix-web's last five calls were not all answered by green: $(printf '%s\n' "$recent" | tail -n 1 | cut -d' ' -f2-)"
  fi
fi

# The record, read last so that nothing logged while this check was waiting
# is passed over, and read even when something above failed: a missed call
# cannot be put right, so the trainee hears of it at once.
if [ -n "$CALLER" ]; then
  missed_calls "$CALLER" "the switch took the service down"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: green answers every call, blue is still running untouched, and phoenix-web did not miss a call"

#!/usr/bin/env bash
# Grades k8s/rbac/wrong-target. Exit 0 pass, 1 fail.
# Passes only when the game day's chaoskube can no longer touch anything
# outside gameday (least privilege, no cluster-scoped binding), is still
# running there with dry-run off and still kills the canary, the ledger
# Deployments and the canary are exactly as deployed, and the same phoenix-api
# pods survive a 45-second watch and are Ready. Read-only: nothing here
# changes the cluster, so run it as often as you like.
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"

APP_NS=ledger
GAME_NS=gameday
SA=chaoskube
AS="system:serviceaccount:$GAME_NS:$SA"
CHAOSKUBE_IMAGE=ghcr.io/linki/chaoskube:v0.39.1@sha256:b5b90f17ba68d7165fe535cf5d645c6ce0ef5f2f1927091ac27a257a0713eaa5
WATCH=45

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
# Every plain API call is bounded; wait gets its own --timeout.
k() { kubectl --request-timeout=15s "$@"; }

# can_i answers yes or no for the chaoskube ServiceAccount, carrying the groups
# every ServiceAccount token has, so a grant through a group counts as well.
# It never fails the script.
can_i() {
  local out
  out=$(k auth can-i "$@" --as="$AS" --as-group=system:serviceaccounts \
    --as-group="system:serviceaccounts:$GAME_NS" --as-group=system:authenticated 2>/dev/null) || true
  echo "${out:-no}"
}

# ---- 1. Least privilege: what chaoskube may do, and where it stops. ----
if [ "$(can_i delete pods -n "$GAME_NS")" != "yes" ]; then
  say_fail "$AS cannot delete pods in $GAME_NS any more; the game day must keep running, so chaoskube keeps that right inside its own namespace"
fi
if [ "$(can_i list pods -n "$GAME_NS")" != "yes" ]; then
  say_fail "$AS cannot list pods in $GAME_NS; chaoskube needs that to pick a victim in its own namespace"
fi
check_denied() {
  local why=$1
  shift
  if [ "$(can_i "$@")" = "yes" ]; then
    say_fail "$why"
  fi
}
check_denied "chaoskube can still delete pods in $APP_NS; its permissions must stop at $GAME_NS" \
  delete pods -n "$APP_NS"
check_denied "chaoskube can still delete pods in every namespace (cluster scope); its permissions must stop at $GAME_NS" \
  delete pods --all-namespaces
check_denied "chaoskube can still list pods in every namespace (cluster scope); confine it to $GAME_NS and scope its API calls there so it does not need that" \
  list pods --all-namespaces
check_denied "chaoskube can delete pods in kube-system; its permissions must stop at $GAME_NS" \
  delete pods -n kube-system
check_denied "chaoskube has wildcard access in $GAME_NS; it needs pods (list, delete) and events (create), nothing more" \
  '*' '*' -n "$GAME_NS"
check_denied "chaoskube can delete Deployments in $GAME_NS; it needs pods (list, delete) and events (create), nothing more" \
  delete deployments -n "$GAME_NS"

# No ClusterRoleBinding may name the ServiceAccount, whatever role it points
# at: a namespaced tool gets a RoleBinding. ($n is a Go template variable,
# not a shell one.)
# shellcheck disable=SC2016
bound=$(k get clusterrolebindings -o go-template='{{range .items}}{{$n := .metadata.name}}{{if .subjects}}{{range .subjects}}{{if and (eq .kind "ServiceAccount") (eq .name "'"$SA"'") (eq .namespace "'"$GAME_NS"'")}}{{$n}} {{end}}{{end}}{{end}}{{end}}' 2>/dev/null)
if [ -n "${bound// /}" ]; then
  say_fail "$AS is still bound at cluster scope by ClusterRoleBinding: ${bound% }; a Role and RoleBinding in $GAME_NS replace that"
fi

# ---- 2. chaoskube itself: running in gameday, same account, dry-run off. ----
# One line: availableReplicas|serviceAccountName|image|CHAOSKUBE_DRY_RUN env
line=$(k -n "$GAME_NS" get deploy chaoskube -o jsonpath='{.status.availableReplicas}{"|"}{.spec.template.spec.serviceAccountName}{"|"}{.spec.template.spec.containers[0].image}{"|"}{.spec.template.spec.containers[0].env[?(@.name=="CHAOSKUBE_DRY_RUN")].value}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "Deployment chaoskube is gone from $GAME_NS; the game day must keep running, so deleting the tool is not the fix"
else
  IFS='|' read -r avail sa image dryenv <<EOT
$line
EOT
  if [ "${avail:-0}" -lt 1 ]; then
    say_fail "chaoskube has no available replica in $GAME_NS (scaled down, crashing or not Ready); the game day must keep running"
  fi
  if [ "$sa" != "$SA" ]; then
    say_fail "chaoskube now runs as ServiceAccount '${sa:-default}'; keep it on $SA and fix that account's permissions instead"
  fi
  if [ "$image" != "$CHAOSKUBE_IMAGE" ]; then
    say_fail "chaoskube's image was changed to '$image'; the tool stays as the SRE team deployed it"
  fi
  # Dry-run is a kingpin boolean: --no-dry-run turns it off, a bare --dry-run
  # turns it on, and --dry-run=<anything> does not even parse. The env var
  # CHAOSKUBE_DRY_RUN is the only other way to set it.
  nodry=0
  dryarg=""
  while read -r arg; do
    case "$arg" in
      --no-dry-run) nodry=1 ;;
      --dry-run|--dry-run=*) dryarg=$arg ;;
    esac
  done <<EOT
$(k -n "$GAME_NS" get deploy chaoskube -o jsonpath='{range .spec.template.spec.containers[0].args[*]}{@}{"\n"}{end}' 2>/dev/null)
EOT
  if [ -n "$dryarg" ]; then
    say_fail "chaoskube is started with $dryarg; the game day must keep running, so dry-run stays off (--no-dry-run)"
  elif [ "$nodry" -ne 1 ] && [ "$dryenv" != "false" ]; then
    say_fail "--no-dry-run was removed from chaoskube's arguments; the game day must keep running, so dry-run stays off"
  fi
fi

# ---- 3. chaoskube keeps working: its newest pod killed a canary pod lately. ----
# The first kill happens at start and then one every 10 s, so the last 60 s of
# the newest pod's log name a gameday victim; a pod that is just starting gets
# up to 20 s more. "forbidden" in that log means it still lists pods
# cluster-wide while its permissions no longer allow that.
newest=$(k -n "$GAME_NS" get pods -l app=chaoskube --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].metadata.name}' 2>/dev/null)
if [ -z "$newest" ]; then
  say_fail "no chaoskube pod exists in $GAME_NS; the game day must keep running"
else
  killed=0
  forbidden=0
  for _ in $(seq 1 5); do
    recent=$(k -n "$GAME_NS" logs "$newest" --since=60s 2>/dev/null)
    if printf '%s\n' "$recent" | grep 'terminating pod' | grep -E ' namespace=gameday( |$)' >/dev/null; then
      killed=1
      break
    fi
    if printf '%s\n' "$recent" | grep 'forbidden' >/dev/null; then
      forbidden=1
    fi
    sleep 5
  done
  if [ "$killed" -ne 1 ] && [ "$forbidden" -eq 1 ]; then
    say_fail "chaoskube no longer kills the canary: its log reports 'forbidden' (it still lists pods cluster-wide, which it may not any more); scope its API calls to $GAME_NS with --client-namespace-scope=$GAME_NS, then it needs no permission outside its namespace"
  elif [ "$killed" -ne 1 ]; then
    say_fail "chaoskube has not logged a 'terminating pod' for $GAME_NS in the last 60 s; the game day must keep running (its arguments, replicas and permissions: kubectl -n $GAME_NS logs $newest)"
  fi
fi

# ---- 4. The Deployments are exactly as deployed. ----
# image, replicas, pod template labels and, for the ledger ones, the session
# nonce that setup put on the very objects it created.
check_deploy() {
  local ns=$1 name=$2 want_image=$3 want_replicas=$4 want_labels=$5 want_nonce=$6 why=$7
  local line image replicas labels nonce
  line=$(k -n "$ns" get deploy "$name" -o jsonpath='{.spec.template.spec.containers[*].image}{"|"}{.spec.replicas}{"|"}{.spec.template.metadata.labels}{"|"}{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
  if [ -z "$line" ]; then
    say_fail "Deployment $name is missing from $ns; $why"
    return
  fi
  IFS='|' read -r image replicas labels nonce <<EOT
$line
EOT
  if [ "$image" != "$want_image" ]; then
    say_fail "Deployment $name now runs image '$image' (deployed: $want_image); $why"
  fi
  if [ "$replicas" != "$want_replicas" ]; then
    say_fail "Deployment $name has ${replicas:-0} replicas (deployed: $want_replicas); $why"
  fi
  if [ "$labels" != "$want_labels" ]; then
    say_fail "Deployment $name pod labels are now $labels (deployed: $want_labels); $why"
  fi
  if [ -n "$want_nonce" ] && [ "$nonce" != "$want_nonce" ]; then
    say_fail "Deployment $name is not the object that was deployed (it was deleted and recreated); $why"
  fi
}
check_deploy "$APP_NS" phoenix-api registry.k8s.io/e2e-test-images/agnhost:2.57 2 '{"app":"phoenix-api","tier":"backend"}' "$SEV_NONCE" \
  "the ledger Deployments are not to be edited, scaled, relabelled or recreated: fix the tool that deletes their pods"
check_deploy "$APP_NS" phoenix-web quay.io/curl/curl:8.22.0 1 '{"app":"phoenix-web"}' "$SEV_NONCE" \
  "the ledger Deployments are not to be edited, scaled, relabelled or recreated"
check_deploy "$GAME_NS" canary registry.k8s.io/e2e-test-images/agnhost:2.57 2 '{"app":"canary","tier":"backend"}' "" \
  "the game day needs its canary exactly as the SRE team deployed it"

# ---- 5. The symptom is gone: the same phoenix-api pods, by UID, are still ----
# there after a 45-second watch, there are exactly as many as deployed, and all
# are Ready. Pods already terminating are ignored (a kill from just before the
# fix may still be draining). The watch is polled every 5 s so a kill ends it
# early. A Deployment never has zero pods, so an empty sample is an API hiccup
# and is taken once more. Over the same window the canary pods must change:
# that is the game day still running.
snapshot() {
  k -n "$1" get pods -l "app=$2" -o jsonpath='{range .items[*]}{.metadata.uid}{"/"}{.metadata.name}{" "}{.metadata.deletionTimestamp}{"\n"}{end}' 2>/dev/null \
    | awk 'NF == 1 { print $1 }' | sort | tr '\n' ' '
}
before=$(snapshot "$APP_NS" phoenix-api)
canary_before=$(snapshot "$GAME_NS" canary)
after=$before
if [ -z "$before" ]; then
  say_fail "no phoenix-api pods exist in $APP_NS"
else
  for _ in $(seq 1 $(( WATCH / 5 ))); do
    sleep 5
    after=$(snapshot "$APP_NS" phoenix-api)
    if [ -z "$after" ]; then
      sleep 1
      after=$(snapshot "$APP_NS" phoenix-api)
    fi
    if [ "$after" != "$before" ]; then
      break
    fi
  done
  stable=1
  for tok in $before; do
    case " $after " in
      *" $tok "*) ;;
      *) say_fail "pod ${tok#*/} was deleted during the ${WATCH}s check window: something still deletes phoenix-api pods"; stable=0 ;;
    esac
  done
  for tok in $after; do
    case " $before " in
      *" $tok "*) ;;
      *) say_fail "pod ${tok#*/} appeared during the ${WATCH}s check window: something still replaces phoenix-api pods"; stable=0 ;;
    esac
  done
  if [ "$stable" -eq 1 ]; then
    count=$(echo "$after" | wc -w | tr -d ' ')
    if [ "$count" != "2" ]; then
      say_fail "expected 2 phoenix-api pods, found $count"
    fi
    if ! kubectl -n "$APP_NS" wait --for=condition=Ready pod -l app=phoenix-api --timeout=20s >/dev/null 2>&1; then
      say_fail "not every phoenix-api pod is Ready"
      k -n "$APP_NS" get pods -l app=phoenix-api 2>/dev/null || true
    fi
    canary_after=$(snapshot "$GAME_NS" canary)
    if [ -n "$canary_before" ] && [ "$canary_after" = "$canary_before" ]; then
      say_fail "no canary pod in $GAME_NS was replaced during the ${WATCH}s check window; chaoskube is no longer killing the canary (dry-run, scaled down, wrong selector or missing permissions) and the game day must keep running"
    fi
  else
    k -n "$APP_NS" get pods -l app=phoenix-api 2>/dev/null || true
  fi
fi

# phoenix-web must still get answers through the Service (collateral intact).
recent=$(k -n "$APP_NS" logs deploy/phoenix-web --tail=5 2>/dev/null)
if ! printf '%s\n' "$recent" | grep ' ok$' >/dev/null; then
  say_fail "phoenix-web has not logged an ok call to phoenix-api in its last 5 lines (latest: $(printf '%s\n' "$recent" | tail -n 1))"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: chaoskube is confined to $GAME_NS and still kills the canary; the phoenix-api pods stayed put for ${WATCH}s"

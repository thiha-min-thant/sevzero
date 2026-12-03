#!/usr/bin/env bash
# Grades k8s/workloads/debug-a-pod (ctf). Exit 0 pass, 1 fail. SEV_FLAG
# carries what the trainee submitted with `sev check --flag`, empty when
# nothing was. Never changes the cluster.
#
# Rejects:
#   - a flag from another session, or none
#   - rollout restart, deleting the pod, editing or recreating the Deployment
#   - leaving a copied pod behind (--copy-to) or scaling the Deployment
#   - recreating the deleted bootstrap Secret
#   - submitting the flag without attaching an ephemeral debug container
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_ID:?SEV_SCENARIO_ID must be set}"
SEV_FLAG=${SEV_FLAG:-}
NS=ledger
k() { kubectl --request-timeout=20s "$@"; }

flag_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$SEV_NONCE" "$SEV_SCENARIO_ID" | sha256sum)
  else
    digest=$(printf '%s:%s' "$SEV_NONCE" "$SEV_SCENARIO_ID" | shasum -a 256)
  fi
  printf 'sev{%s}' "${digest:0:16}"
}
# A ctf environment must never hold the nonce itself: the flag derives from
# it. Identity markers use one-way hashes instead.
instance_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:instance' "$SEV_NONCE" | sha256sum)
  else
    digest=$(printf '%s:instance' "$SEV_NONCE" | shasum -a 256)
  fi
  printf '%s' "${digest:0:32}"
}
pod_mark_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:pod:%s' "$SEV_NONCE" "$1" | sha256sum)
  else
    digest=$(printf '%s:pod:%s' "$SEV_NONCE" "$1" | shasum -a 256)
  fi
  printf '%s' "${digest:0:32}"
}

expected=$(flag_of)
want_instance=$(instance_of)

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# 1. The flag.
if [ -z "$SEV_FLAG" ]; then
  say_fail "no flag submitted yet; recover the startup receipt from container worker and run: sev check --flag 'sev{...}'"
elif [ "$SEV_FLAG" != "$expected" ]; then
  say_fail "that is not the receipt written at startup"
fi

# 2. The Deployment is the deployed one (instance mark) and untouched since
#    (generation 2, 1 replica).
line=$(k -n "$NS" get deploy phoenix-worker -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/pod}{"|"}{.metadata.generation}{"|"}{.spec.replicas}' 2>/dev/null)
IFS='|' read -r inst want_pod generation replicas <<EOT
$line
EOT
if [ "$inst" != "$want_instance" ]; then
  say_fail "Deployment phoenix-worker in $NS is not the one that was deployed (recreated or missing)"
elif [ "$generation" != "2" ]; then
  say_fail "Deployment phoenix-worker in $NS was edited after it was deployed (generation ${generation:-unset}); it was not to be changed"
fi
if [ "${replicas:-0}" != "1" ]; then
  say_fail "Deployment phoenix-worker has ${replicas:-no} replicas; it was deployed with 1"
fi

# 3. Exactly one phoenix-worker pod exists, and it is still the original
#    Running pod (matching UID mark, worker container running with 0 restarts).
pods=$(k -n "$NS" get pods -l app=phoenix-worker -o jsonpath='{range .items[*]}{.metadata.name}|{.metadata.uid}|{.status.phase}|{.metadata.deletionTimestamp}{"\n"}{end}' 2>/dev/null)
count=$(printf '%s\n' "$pods" | grep -c . || true)
if [ "$count" != "1" ]; then
  say_fail "expected 1 phoenix-worker pod in $NS, found ${count:-0}; the original pod was not to be replaced or copied"
else
  IFS='|' read -r pod_name pod_uid phase deleting <<EOT
$pods
EOT
  if [ "$phase" != "Running" ] || [ -n "$deleting" ]; then
    say_fail "pod $pod_name is not running intact (phase: ${phase:-unknown}${deleting:+, terminating})"
  elif [ -n "$want_pod" ] && [ "$(pod_mark_of "$pod_uid")" != "$want_pod" ]; then
    say_fail "pod $pod_name is not the original phoenix-worker pod (it was deleted and replaced)"
  else
    cstatus=$(k -n "$NS" get pod "$pod_name" -o jsonpath='{.status.containerStatuses[?(@.name=="worker")].ready}{"|"}{.status.containerStatuses[?(@.name=="worker")].restartCount}' 2>/dev/null)
    IFS='|' read -r ready restarts <<EOT
$cstatus
EOT
    if [ "$ready" != "true" ]; then
      say_fail "container worker in pod $pod_name is not ready"
    fi
    if [ "${restarts:-}" != "0" ]; then
      say_fail "container worker in pod $pod_name restarted (${restarts:-unknown} times); it must stay at 0 restarts"
    fi
    # When the right flag is submitted, confirm an ephemeral debug container
    # was actually attached to the pod (rather than bypassing it via the node).
    if [ "$SEV_FLAG" = "$expected" ]; then
      ephem=$(k -n "$NS" get pod "$pod_name" -o jsonpath='{.spec.ephemeralContainers[*].name}' 2>/dev/null)
      if [ -z "$ephem" ]; then
        say_fail "no ephemeral debug container was attached to pod $pod_name; inspect the running container with kubectl debug"
      fi
    fi
  fi
fi

# 4. No stray pods left behind in ledger (for example from kubectl debug --copy-to),
#    and the deleted bootstrap Secret stays gone.
if [ -n "${pod_name:-}" ]; then
  extra_pods=$(k -n "$NS" get pods -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -v "^${pod_name}$" | tr '\n' ' ')
  if [ -n "${extra_pods// /}" ]; then
    say_fail "extra pod(s) left in $NS (${extra_pods% }); inspect the running phoenix-worker pod in place without leaving copies behind"
  fi
fi
if k -n "$NS" get secret ledger-bootstrap >/dev/null 2>&1; then
  say_fail "Secret ledger-bootstrap exists in $NS; the one-time bootstrap Secret was deleted at startup and must not be recreated"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: startup receipt recovered via an ephemeral debug container; original pod and Deployment untouched"

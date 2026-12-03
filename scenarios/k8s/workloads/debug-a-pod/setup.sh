#!/usr/bin/env bash
# Plants the flag for k8s/workloads/debug-a-pod: creates a one-time bootstrap
# Secret holding the session flag, rolls out phoenix-worker so its init
# container copies the receipt into the pod's emptyDir volume, then deletes
# the bootstrap Secret so the receipt lives only in the running pod's volume
# (mounted into a minimal container with no shell). Runs on the host with
# kubectl only, written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_ID:?SEV_SCENARIO_ID must be set}"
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
  kubectl --request-timeout=10s -n "$NS" get all,secret >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}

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

FLAG=$(flag_of)

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k -n "$NS" create secret generic ledger-bootstrap --from-literal="receipt=$FLAG" >/dev/null \
  || die "could not create the bootstrap Secret"
k apply -f manifests/10-phoenix-worker.yaml >/dev/null || die "could not apply phoenix-worker"
kubectl -n "$NS" rollout status deploy/phoenix-worker --timeout="$(budget 180)s" >/dev/null \
  || die "phoenix-worker did not roll out"

# The init container has finished and worker is running; remove the one-time
# bootstrap Secret so no Kubernetes object holds the flag.
k -n "$NS" delete secret ledger-bootstrap >/dev/null || die "could not delete the bootstrap Secret"
mark "bootstrap Secret removed after rollout"

pod_line=$(k -n "$NS" get pods -l app=phoenix-worker --field-selector=status.phase=Running \
  -o jsonpath='{range .items[*]}{.metadata.name}|{.metadata.uid}{"\n"}{end}') || die "could not find phoenix-worker pod"
pod_name=${pod_line%%|*}
pod_uid=${pod_line#*|}
pod_uid=${pod_uid%%$'\n'*}
[ -n "$pod_name" ] && [ -n "$pod_uid" ] || die "expected one running phoenix-worker pod"

# One update to the Deployment: stamps the one-way instance and pod marks so
# metadata.generation is 2 and SEV_NONCE never appears in any cluster object.
k -n "$NS" annotate deploy phoenix-worker \
  "ledger.internal/instance=$(instance_of)" \
  "ledger.internal/pod=$(pod_mark_of "$pod_uid")" \
  --overwrite >/dev/null || die "could not tag phoenix-worker"

# Verify the cluster holds neither the flag nor the nonce in any object.
dump=$(k get all,cm,secret -A -o yaml 2>/dev/null || true)
if printf '%s\n' "$dump" | grep -F "$SEV_NONCE" >/dev/null; then
  die "SEV_NONCE leaked into a cluster object"
fi
if printf '%s\n' "$dump" | grep -F 'sev{' >/dev/null; then
  die "flag leaked into a cluster object"
fi

# Verify kubectl exec cannot run a shell inside container worker.
if kubectl --request-timeout=15s -n "$NS" exec "$pod_name" -c worker -- /bin/sh -c true >/dev/null 2>&1; then
  die "container worker unexpectedly has /bin/sh"
fi

mark "phoenix-worker running ($pod_name) with no shell and receipt only in emptyDir"

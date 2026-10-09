#!/usr/bin/env bash
# Plants the flag for k8s/config/stale-environment: deploys phoenix-api with
# the previous token in the ConfigMap, waits for the pod to snapshot it into
# its environment, then rotates the ConfigMap the way the platform tool
# does. The previous value then exists only inside the running container.
# Runs on the host with kubectl only, written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_ID:?SEV_SCENARIO_ID must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
ROTATED=tok-2f8c41d9e0b7a635   # what the platform tool wrote yesterday evening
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
  kubectl --request-timeout=10s -n "$NS" get all,cm >&2 || true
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
# it. Identity markers use this one-way token instead.
instance_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:instance' "$SEV_NONCE" | sha256sum)
  else
    digest=$(printf '%s:instance' "$SEV_NONCE" | shasum -a 256)
  fi
  printf '%s' "${digest:0:32}"
}
FLAG=$(flag_of)

# The ConfigMap first, with the previous token, so the pod starts with it.
k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"
k apply -f manifests/10-configmap.yaml >/dev/null || die "could not apply the ConfigMap"
k -n "$NS" patch configmap ledger-config --type=merge -p "{\"data\":{\"SETTLEMENT_BATCH_TOKEN\":\"$FLAG\"}}" >/dev/null \
  || die "could not set the previous token"
k apply -f manifests/20-phoenix-api.yaml >/dev/null || die "could not apply the Deployment"
# The instance token (never the nonce) on the Deployment lets check.sh tell the deployed object from a
# recreated look-alike; this is its only update, so metadata.generation is 2.
k -n "$NS" annotate deploy phoenix-api "ledger.internal/instance=$(instance_of)" --overwrite >/dev/null \
  || die "could not tag the Deployment"
kubectl -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget 120)s" >/dev/null || die "phoenix-api did not roll out"
mark "phoenix-api running with the previous token"

# The pod has the value; now the rotation, in place, no history.
k -n "$NS" patch configmap ledger-config --type=merge -p "{\"data\":{\"SETTLEMENT_BATCH_TOKEN\":\"$ROTATED\"}}" >/dev/null \
  || die "could not rotate the token"
mark "token rotated in the ConfigMap"

# The state the trainee meets: the ConfigMap says rotated, the container
# still says the previous value.
for _ in $(seq 1 20); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  # shellcheck disable=SC2016
  inside=$(kubectl --request-timeout=20s -n "$NS" exec deploy/phoenix-api -- sh -c 'printf %s "$SETTLEMENT_BATCH_TOKEN"' 2>/dev/null || true)
  stored=$(k -n "$NS" get configmap ledger-config -o jsonpath='{.data.SETTLEMENT_BATCH_TOKEN}' 2>/dev/null || true)
  if [ "$inside" = "$FLAG" ] && [ "$stored" = "$ROTATED" ]; then
    mark "the pod still holds the previous token"
    exit 0
  fi
  sleep 3
done
die "the pod does not hold the previous token (inside: ${inside:-none})"

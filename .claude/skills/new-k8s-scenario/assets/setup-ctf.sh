#!/usr/bin/env bash
# Plants the flag for __ID__: applies the manifests, hides the flag where
# the investigation leads (a running container's environment, a terminated
# pod's log, an object the trainee has to find) and waits for the state the
# trainee will meet. Runs on the host with kubectl only, written for bash
# 3.2. One wall-clock deadline keeps the whole script inside sev's 5-minute
# kill, after which sev discards everything the script printed.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_ID:?SEV_SCENARIO_ID must be set}"
cd "$SEV_SCENARIO_DIR"

NS=__NS__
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

# The flag, as spec/scenario-format.md defines it: sev{ + 16 hex of
# sha256("$SEV_NONCE:$SEV_SCENARIO_ID") + }. check.sh computes the same.
# shasum is the macOS spelling; sha256sum the Linux one.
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

k apply -f manifests/ >/dev/null || die "could not apply the manifests"
# TODO: put the flag where only the investigation finds it, e.g. a ConfigMap
#       value the pod snapshots at start and that is rotated afterwards.
#       Once setup is done, `kubectl get all,cm,secret -A -o yaml | grep sev{`
#       must find nothing.
: "$FLAG"

# The instance token (never the nonce) on the Deployment lets check.sh tell the deployed object from a
# recreated look-alike; this is its only update, so metadata.generation is 2.
k -n "$NS" annotate deploy __APP__ "__NS__.internal/instance=$(instance_of)" --overwrite >/dev/null \
  || die "could not tag the Deployment"
kubectl -n "$NS" rollout status deploy/__APP__ --timeout="$(budget 120)s" >/dev/null || die "__APP__ did not roll out"
mark "manifests applied"

# TODO: the state the trainee meets (rotate the value, delete the Job...).

# Wait for it, bounded by the loop and by the deadline.
for _ in $(seq 1 40); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if false; then # TODO: the condition
    mark "ready"
    exit 0
  fi
  sleep 3
done
die "the state never appeared"

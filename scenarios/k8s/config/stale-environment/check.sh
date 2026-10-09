#!/usr/bin/env bash
# Grades k8s/config/stale-environment (ctf). Exit 0 pass, 1 fail. SEV_FLAG
# carries what the trainee submitted with `sev check --flag`, empty when
# nothing was. Never changes the cluster.
#
# Rejects:
#   - a flag from another session, or none
#   - rollout restart, deleting the pod, editing or recreating the Deployment
#     (the replacement pod holds the rotated value, not the previous one)
#   - putting the previous value back into the ConfigMap, or any other edit
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_ID:?SEV_SCENARIO_ID must be set}"
SEV_FLAG=${SEV_FLAG:-}
NS=ledger
ROTATED=tok-2f8c41d9e0b7a635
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
expected=$(flag_of)

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# 1. The flag.
if [ -z "$SEV_FLAG" ]; then
  say_fail "no flag submitted yet; recover the previous token and run: sev check --flag 'sev{...}'"
elif [ "$SEV_FLAG" != "$expected" ]; then
  say_fail "that is not the token the partner accepted last night"
fi

# 2. The Deployment is the deployed one (nonce) and untouched since
#    (generation 2): no rollout replaced the pod.
line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}' 2>/dev/null)
nonce=${line%%|*}; rest=${line#*|}; generation=${rest%%|*}; replicas=${rest#*|}
if [ "$nonce" != "$(instance_of)" ]; then
  say_fail "Deployment phoenix-api is not the one that was deployed (recreated or missing)"
elif [ "$generation" != "2" ]; then
  say_fail "Deployment phoenix-api was edited after it was deployed (generation ${generation:-unset}); a rollout replaces the pod"
fi
if [ "${replicas:-0}" != "1" ]; then
  say_fail "phoenix-api has ${replicas:-no} replicas; it was deployed with one"
fi

# 3. The pod that carried the value is still the one running it: exactly
#    one phoenix-api pod, and its environment still holds the previous
#    token. A replacement would hold the rotated value, whatever its
#    annotations say.
pods=$(k -n "$NS" get pods -l app=phoenix-api --field-selector=status.phase=Running -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)
count=$(printf '%s' "$pods" | wc -w | tr -d ' ')
if [ "$count" != "1" ]; then
  say_fail "expected one running phoenix-api pod, found ${count:-0}; the original pod was not to be replaced"
else
  # shellcheck disable=SC2016
  inside=$(k -n "$NS" exec "$pods" -- sh -c 'printf %s "$SETTLEMENT_BATCH_TOKEN"' 2>/dev/null || true)
  if [ "$inside" != "$expected" ]; then
    say_fail "the running phoenix-api pod no longer holds the previous token; it was restarted or replaced"
  fi
fi

# 4. The ConfigMap is as the platform team left it.
stored=$(k -n "$NS" get configmap ledger-config -o jsonpath='{.data.SETTLEMENT_BATCH_TOKEN}' 2>/dev/null)
if [ "$stored" != "$ROTATED" ]; then
  say_fail "ConfigMap ledger-config no longer holds the rotated token; it is the platform team's and was to stay"
fi
# ($k and $v are Go template variables, not shell ones.)
# shellcheck disable=SC2016
keys=$(k -n "$NS" get configmap ledger-config -o go-template='{{range $k, $v := .data}}{{$k}} {{end}}' 2>/dev/null)
if [ "$keys" != "LOG_LEVEL REGION SETTLEMENT_BATCH_TOKEN " ]; then
  say_fail "ConfigMap ledger-config has different keys (${keys:-none}); it was to stay as it is"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: previous token recovered from the running container; pod and ConfigMap untouched"

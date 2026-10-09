#!/usr/bin/env bash
# Grades __ID__ (ctf). Exit 0 pass, 1 fail. SEV_FLAG carries what the
# trainee submitted with `sev check --flag`, empty when nothing was. One
# FAIL line per problem; never changes the cluster; stays inside 2 minutes.
#
# Rejects (list them here so reviewers can try them):
#   - a flag from another session, or none
#   - TODO: restarting, deleting or recreating the pod that carried the flag
#   - TODO: editing the object the brief said to leave alone
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_ID:?SEV_SCENARIO_ID must be set}"
SEV_FLAG=${SEV_FLAG:-}
NS=__NS__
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

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# 1. The flag.
if [ -z "$SEV_FLAG" ]; then
  say_fail "no flag submitted yet; find it and run: sev check --flag 'sev{...}'"
elif [ "$SEV_FLAG" != "$(flag_of)" ]; then
  say_fail "that is not this session's flag"
fi

# 2. Collateral: the Deployment is the deployed one (nonce) and untouched
#    since setup (generation 2), so no rollout replaced the pod.
line=$(k -n "$NS" get deploy __APP__ -o jsonpath='{.metadata.annotations.__NS__\.internal/instance}{"|"}{.metadata.generation}' 2>/dev/null)
nonce=${line%%|*}; generation=${line#*|}
if [ "$nonce" != "$(instance_of)" ]; then
  say_fail "Deployment __APP__ is not the one that was deployed (recreated or missing)"
elif [ "$generation" != "2" ]; then
  say_fail "Deployment __APP__ was edited after it was deployed (generation ${generation:-unset}); it was not to be changed"
fi

# 3. Evidence kept.
# TODO: e.g. the pod has restartCount 0 and is owned by the one ReplicaSet,
#       the rotated ConfigMap still holds the rotated value.

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: TODO one line that says what was found and what is still intact"

#!/usr/bin/env bash
# Grades __ID__. Exit 0 pass, 1 fail. One FAIL line per problem, in words the
# trainee can act on; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (list them here so reviewers can try them):
#   - TODO: editing or recreating the Deployment (nonce + generation)
#   - TODO: scaling to zero, deleting the namespace, cluster-admin
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
NS=__NS__
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# 1. The application was not changed to sidestep the problem: same object
#    (nonce), untouched since setup (generation 2), replicas as deployed.
line=$(k -n "$NS" get deploy __APP__ -o jsonpath='{.metadata.annotations.__NS__\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}' 2>/dev/null)
nonce=${line%%|*}; rest=${line#*|}; generation=${rest%%|*}; replicas=${rest#*|}
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment __APP__ is not the one that was deployed (recreated or missing); fix the platform, not the application"
elif [ "$generation" != "2" ]; then
  say_fail "Deployment __APP__ was edited after it was deployed (generation ${generation:-unset}); it was not to be changed"
fi
if [ "${replicas:-0}" -lt 1 ]; then
  say_fail "__APP__ was scaled to zero; it has to run"
fi

# 2. The injection or misconfiguration is gone, not hidden.
# TODO: e.g. no chaos object selects the namespace, the selector matches,
#       the RoleBinding is namespaced (kubectl auth can-i ... --as=...).

# 3. The symptom is gone: observe over a bounded window.
ok=0
for _ in $(seq 1 10); do
  if k -n "$NS" logs deploy/__APP__-client --tail=1 2>/dev/null | grep 'ok: __APP__ answered' >/dev/null; then
    ok=1
    break
  fi
  sleep 3
done
if [ "$ok" -ne 1 ]; then
  say_fail "the client still cannot reach __APP__"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: TODO one line that says what is right now"

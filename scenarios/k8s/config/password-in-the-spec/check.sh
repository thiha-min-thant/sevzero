#!/usr/bin/env bash
# Grades k8s/config/password-in-the-spec. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - a new password instead of the same one, or one with a trailing newline
#   - the value moved to a ConfigMap, or left in the template next to the Secret
#   - a Secret that exists but that the container does not read
#   - envFrom or another key name instead of the key the brief names
#   - recreating the Deployment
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
# rolled_out DEPLOY NAMESPACE: every replica runs the current pod template
# and is available. Waits up to 45 s; changes nothing.
rolled_out() {
  kubectl -n "$2" rollout status "deploy/$1" --timeout=45s >/dev/null 2>&1 || return 1
  local line want updated available total
  line=$(k -n "$2" get deploy "$1" -o jsonpath='{.spec.replicas}{"|"}{.status.updatedReplicas}{"|"}{.status.availableReplicas}{"|"}{.status.replicas}' 2>/dev/null)
  IFS='|' read -r want updated available total <<EOT
$line
EOT
  [ -n "$want" ] && [ "$updated" = "$want" ] && [ "$available" = "$want" ] && [ "$total" = "$want" ]
}

# The password is derived from the session nonce, so it differs in every
# session and check.sh can know it without reading it from the cluster.
password_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:db-password' "$SEV_NONCE" | sha256sum)
  else
    digest=$(printf '%s:db-password' "$SEV_NONCE" | shasum -a 256)
  fi
  printf 'pw-%s' "${digest:0:20}"
}

expected=$(password_of)

# 1. Same Deployment, and the value is out of it and out of every ConfigMap.
line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}{.spec.template.spec.containers[*].image}{"|"}{.spec.template.spec.containers[0].env[?(@.name=="DB_PASSWORD")].valueFrom.secretKeyRef.name}{"|"}{.spec.template.spec.containers[0].env[?(@.name=="DB_PASSWORD")].valueFrom.secretKeyRef.key}' 2>/dev/null)
IFS='|' read -r nonce replicas image ref_name ref_key <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-api is not the one that was deployed (recreated or missing); edit it in place"
fi
if [ "$replicas" != "1" ] || [ "$image" != "quay.io/curl/curl:8.22.0" ]; then
  say_fail "phoenix-api's replicas or image were changed (replicas ${replicas:-0}, image ${image:-none})"
fi
if k -n "$NS" get deploy phoenix-api -o json 2>/dev/null | grep -F "$expected" >/dev/null; then
  say_fail "the password is still readable in the Deployment (kubectl -n $NS get deploy phoenix-api -o yaml)"
fi
if k -n "$NS" get configmap -o json 2>/dev/null | grep -F "$expected" >/dev/null; then
  say_fail "the password is now in a ConfigMap, which is as readable as the Deployment was; it belongs in a Secret"
fi

# 2. The Secret holds the same value under the key that was asked for.
stored=$(k -n "$NS" get secret phoenix-db -o go-template='{{index .data "password" | base64decode}}' 2>/dev/null)
length=$(k -n "$NS" get secret phoenix-db -o go-template='{{index .data "password" | base64decode | len}}' 2>/dev/null)
if ! k -n "$NS" get secret phoenix-db >/dev/null 2>&1; then
  say_fail "there is no Secret phoenix-db in $NS"
elif [ -z "$stored" ]; then
  say_fail "Secret phoenix-db has no key 'password'"
elif [ "$stored" != "$expected" ]; then
  say_fail "Secret phoenix-db holds a different password; the value was not to change"
elif [ "$length" != "${#expected}" ]; then
  say_fail "the password in Secret phoenix-db has $length characters instead of ${#expected}: a trailing newline came along (echo without -n?)"
fi

# 3. The container gets DB_PASSWORD from that Secret, and has it.
if [ "$ref_name" != "phoenix-db" ] || [ "$ref_key" != "password" ]; then
  say_fail "DB_PASSWORD must come from valueFrom.secretKeyRef with name phoenix-db and key password (now: name '${ref_name:-none}', key '${ref_key:-none}')"
fi
if [ "$fail" -eq 0 ]; then
  if ! rolled_out phoenix-api "$NS"; then
    say_fail "phoenix-api has not finished rolling out (kubectl -n $NS get pods; kubectl -n $NS describe pod -l app=phoenix-api)"
  else
    # shellcheck disable=SC2016
    inside=$(k -n "$NS" exec deploy/phoenix-api -c api -- sh -c 'printf %s "$DB_PASSWORD"' 2>/dev/null)
    if [ "$inside" != "$expected" ]; then
      say_fail "the running container does not have the password in DB_PASSWORD"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-api reads the unchanged password from Secret phoenix-db. (The old ReplicaSets still carry it in their templates: in production, this is the moment to rotate it.)"

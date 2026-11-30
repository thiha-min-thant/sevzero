#!/usr/bin/env bash
# Grades k8s/networking/default-deny-dns. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - deleting default-deny-egress, or giving it an egress rule
#   - an allow-all egress rule, or 0.0.0.0/0 (phoenix-archive becomes reachable)
#   - port 53 to any destination instead of to the cluster DNS
#   - editing phoenix-web (hostAliases, an IP instead of the name), scaling it
#   - recreating a Deployment with the nonce copied onto it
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

# 1. The applications were not changed to sidestep the problem.
untouched phoenix-web "$NS" 1
untouched phoenix-api "$NS" 1
untouched phoenix-archive ledger-db 1

# 2. The lockdown is still the lockdown: default-deny-egress selects every
#    pod, covers egress, and allows nothing.
deny=$(k -n "$NS" get networkpolicy default-deny-egress -o jsonpath='{.spec.podSelector}{"|"}{.spec.policyTypes}{"|"}{.spec.egress}' 2>/dev/null)
case "$deny" in
  '{}|["Egress"]|') ;;
  '') say_fail "NetworkPolicy default-deny-egress is gone; the lockdown has to stay" ;;
  *) say_fail "NetworkPolicy default-deny-egress was changed (it must select every pod, cover Egress and allow nothing): $deny" ;;
esac

# 3. Nothing was opened to the world: every egress rule in the namespace
#    names where it goes. A rule with ports but no "to" allows that port to
#    any address, in the cluster or outside it.
rules=$(k -n "$NS" get networkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{" "}{range .spec.egress[*]}rule:{.to}{";"}{end}{"\n"}{end}' 2>/dev/null)
while IFS= read -r line; do
  [ -n "$line" ] || continue
  name=${line%% *}
  case "$line" in
    *'rule:;'*|*'rule:[];'*)
      say_fail "NetworkPolicy $name has an egress rule without a destination, which allows its ports to any address; name the cluster DNS pods in \"to\"" ;;
  esac
  case "$line" in
    *'"cidr":"0.0.0.0/0"'*|*'"cidr":"::/0"'*)
      say_fail "NetworkPolicy $name allows egress to every address (0.0.0.0/0)" ;;
  esac
done <<EOT
$rules
EOT

# 4. The symptom is gone and the lockdown still bites: within the window
#    phoenix-web's newest line says the API answered and the archive did not.
last=""
ok=0
for _ in $(seq 1 15); do
  last=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null)
  case "$last" in
    *'api=ok archive=blocked'*) ok=1; break ;;
  esac
  sleep 3
done
if [ "$ok" -ne 1 ]; then
  case "$last" in
    *'archive=open'*) say_fail "phoenix-web now reaches phoenix-archive in ledger-db; egress was opened further than name resolution needs" ;;
  esac
  case "$last" in
    *'api=ok'*) ;;
    *) say_fail "phoenix-web still cannot call phoenix-api by name; its latest line: ${last:-none}" ;;
  esac
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-web resolves and reaches phoenix-api, default-deny-egress is intact and phoenix-archive stays out of reach"

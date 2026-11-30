#!/usr/bin/env bash
# Grades k8s/networking/archive-ingress. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes. The
# verdict is what the three callers experience, not how the policy reads.
#
# Rejects (reviewers can try them):
#   - namespaceSelector and podSelector as two from entries (reporter gets in)
#   - a podSelector alone (it means app=phoenix-web in ledger-db: nobody gets in)
#   - a policy that selects every pod of ledger-db instead of the archive's
#   - relabelling pods or namespaces to make a simpler policy fit
#   - editing, scaling or recreating a workload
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

DB=ledger-db

# 1. Workloads and namespace labels are as they were.
untouched phoenix-web "$NS" 1
untouched phoenix-reporter "$NS" 1
untouched phoenix-archive "$DB" 1
untouched wren-probe "$DB" 1
for n in "$NS" "$DB"; do
  labels=$(k get namespace "$n" -o jsonpath='{.metadata.labels}' 2>/dev/null)
  if [ "$labels" != "{\"kubernetes.io/metadata.name\":\"$n\"}" ]; then
    say_fail "the labels of namespace $n were changed ($labels); every namespace already has a label a policy can select on"
  fi
done

# 2. The policy that was asked for exists and selects the archive's pods.
policy=$(k -n "$DB" get networkpolicy archive-ingress -o jsonpath='{.spec.podSelector.matchLabels.app}{"|"}{.spec.policyTypes}' 2>/dev/null)
if ! k -n "$DB" get networkpolicy archive-ingress >/dev/null 2>&1; then
  say_fail "there is no NetworkPolicy archive-ingress in $DB"
else
  case "$policy" in
    'phoenix-archive|'*Ingress*) ;;
    'phoenix-archive|'*) say_fail "archive-ingress does not list Ingress in policyTypes" ;;
    *) say_fail "archive-ingress must select the archive's pods (podSelector app=phoenix-archive), not other pods of $DB" ;;
  esac
fi

# 3. What the callers experience, within the window.
state_of() { k -n "$1" logs "deploy/$2" --tail=1 2>/dev/null; }
ok=0
web=""
reporter=""
probe=""
for _ in $(seq 1 15); do
  web=$(state_of "$NS" phoenix-web)
  reporter=$(state_of "$NS" phoenix-reporter)
  probe=$(state_of "$DB" wren-probe)
  case "$web|$reporter|$probe" in
    *archive=open*'|'*archive=blocked*'|'*archive=blocked*) ok=1; break ;;
  esac
  sleep 3
done
if [ "$ok" -ne 1 ]; then
  case "$web" in *archive=open*) ;; *) say_fail "phoenix-web in $NS cannot reach the archive; it is the one caller that must get in" ;; esac
  case "$reporter" in *archive=blocked*) ;; *) say_fail "phoenix-reporter in $NS still reaches the archive; sharing a namespace with phoenix-web must not be enough" ;; esac
  case "$probe" in *archive=blocked*) ;; *) say_fail "wren-probe in $DB still reaches the archive; sharing a namespace with it must not be enough" ;; esac
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the archive accepts phoenix-web from $NS on 8080 and refuses phoenix-reporter and wren-probe"

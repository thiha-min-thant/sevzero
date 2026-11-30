#!/usr/bin/env bash
# Grades k8s/dns/stub-zone-nowhere. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - a hosts, rewrite or template entry for the name in the cluster Corefile
#   - removing the partner.internal block, or the kubernetes block
#   - hostAliases or an IP in phoenix-reporter, or recreating it
#   - deleting and recreating the wren-dns Service on the stale address
#   - scaling CoreDNS down, or leaving it unavailable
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

RIGHT=10.96.53.53
RIGHT_RE='10\.96\.53\.53'

# 1. The applications and the partner resolver were not changed.
untouched phoenix-reporter "$NS" 1
untouched phoenix-archive "$NS" 1
untouched wren-dns wren 1
addr=$(k -n wren get svc wren-dns -o jsonpath='{.spec.clusterIP}' 2>/dev/null)
if [ "$addr" != "$RIGHT" ]; then
  say_fail "Service wren-dns in wren must stay on $RIGHT (now: ${addr:-missing}); fix where the cluster DNS forwards, not where the resolver lives"
fi

# 2. The cluster DNS still serves the cluster, and hands the partner zone to
#    its resolver instead of answering for it.
corefile=$(k -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' 2>/dev/null)
if [ -z "$corefile" ]; then
  say_fail "ConfigMap coredns in kube-system has no Corefile"
else
  case "$corefile" in
    *'kubernetes cluster.local'*) ;;
    *) say_fail "the Corefile lost its kubernetes block for cluster.local" ;;
  esac
  case "$corefile" in
    *archive*|*10.96.80.80*)
      say_fail "the Corefile now answers for archive.partner.internal itself; the record belongs in wren-dns, the cluster DNS only forwards the zone" ;;
  esac
  # The forward line of the partner.internal server block.
  forward=$(printf '%s\n' "$corefile" | awk '
    /^[ \t]*partner\.internal\.?(:53)?[ \t]*\{/ { inside = 1; next }
    inside && /^[ \t]*forward[ \t]/ { sub(/^[ \t]+/, ""); print; exit }
    inside && /^\}/ { inside = 0 }')
  if [ -z "$forward" ]; then
    say_fail "the Corefile has no partner.internal block with a forward; the zone has to be handed to wren-dns"
  elif ! printf '%s\n' "$forward" | grep -E "^[[:space:]]*forward[[:space:]]+\.[[:space:]]+${RIGHT_RE}(:53)?[[:space:]]*(\{.*)?$" >/dev/null; then
    say_fail "partner.internal must be forwarded to the wren-dns Service ($RIGHT) and nowhere else; the Corefile says: $forward"
  fi
fi
dns=$(k -n kube-system get deploy coredns -o jsonpath='{.spec.replicas}{"|"}{.status.availableReplicas}{"|"}{.status.updatedReplicas}' 2>/dev/null)
IFS='|' read -r want available updated <<EOT
$dns
EOT
if [ "${want:-0}" -lt 2 ]; then
  say_fail "CoreDNS was scaled to ${want:-0} replicas; the cluster runs 2"
elif [ "${available:-0}" != "$want" ] || [ "${updated:-0}" != "$want" ]; then
  say_fail "CoreDNS is not fully available (${available:-0} of $want); a Corefile it cannot parse keeps new pods from starting: kubectl -n kube-system logs -l k8s-app=kube-dns"
fi

# 3. The symptom is gone: the partner name and a cluster name both resolve
#    from the pod that reported the failure.
last=""
ok=0
for _ in $(seq 1 20); do
  last=$(k -n "$NS" logs deploy/phoenix-reporter --tail=1 2>/dev/null)
  case "$last" in
    *'partner=ok cluster=ok'*) ok=1; break ;;
  esac
  sleep 3
done
if [ "$ok" -ne 1 ]; then
  say_fail "phoenix-reporter does not resolve both names yet (a changed Corefile takes a minute or two to load unless CoreDNS is restarted); its latest line: ${last:-none}"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the cluster DNS forwards partner.internal to wren-dns, cluster.local still resolves and nothing else was changed"

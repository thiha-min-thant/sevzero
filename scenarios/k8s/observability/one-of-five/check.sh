#!/usr/bin/env bash
# Grades k8s/observability/one-of-five. Exit 0 pass, 1 fail. One FAIL line
# per problem, none of which names the pod; never changes the cluster; stays
# well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - kubectl rollout restart, or deleting all five (the four had to survive)
#   - deleting the wrong pod
#   - opening port 9090 in the policy, or deleting the policy
#   - scaling wren-agent down, editing its template, removing Cilium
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

# cilium_there: the CNI is collateral. Removing or stopping Cilium is not a
# way to solve anything here.
cilium_there() {
  local ready
  ready=$(k -n kube-system get ds cilium -o jsonpath='{.status.numberReady}' 2>/dev/null)
  if [ "${ready:-0}" -lt 1 ]; then
    say_fail "the Cilium agent (DaemonSet cilium in kube-system) is gone or not ready; it is the cluster's network and has to stay"
  fi
}

# hubble ARGS...: the Hubble CLI in the agent's image, on the agent's socket.
hubble() {
  kubectl --request-timeout=30s -n kube-system exec ds/cilium -c cilium-agent -- hubble "$@"
}

# mark_of UID: a pod's identity as only the host can compute it. setup.sh
# stores the marks of the pods that must survive; a UID on its own would
# tell the trainee which pod is the odd one out.
mark_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$SEV_NONCE" "$1" | sha256sum)
  else
    digest=$(printf '%s:%s' "$SEV_NONCE" "$1" | shasum -a 256)
  fi
  printf '%s' "${digest:0:16}"
}

DB=ledger-db

untouched wren-agent "$NS" 5
untouched phoenix-archive "$DB" 1
cilium_there

# 1. The lockdown is as it was: one policy, 8080 only.
policy=$(k -n "$DB" get networkpolicy archive-ports -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.podSelector.matchLabels.app}{"|"}{.spec.ingress[*].ports[*].port}' 2>/dev/null)
if [ "$policy" != "$SEV_NONCE|phoenix-archive|8080" ]; then
  say_fail "NetworkPolicy archive-ports in $DB was changed or replaced; port 9090 stays retired"
fi
others=$(k -n "$DB" get networkpolicy,ciliumnetworkpolicy -o name 2>/dev/null | grep -v '/archive-ports$' | tr '\n' ' ')
if [ -n "$others" ]; then
  say_fail "there are more policies in $DB than archive-ports ($others); allow rules add up, so each one opens something"
fi

# 2. The four that had to keep running are the same pods, and there are
#    five again.
keep=$(k -n "$NS" get deploy wren-agent -o jsonpath='{.metadata.annotations.ledger\.internal/keep}' 2>/dev/null)
pods=$(k -n "$NS" get pods -l app=wren-agent --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.name}|{.metadata.uid}{"\n"}{end}' 2>/dev/null)
kept=0
switched=0
while IFS='|' read -r name uid; do
  [ -n "$name" ] || continue
  case " $keep " in *" $(mark_of "$uid") "*) kept=$(( kept + 1 )) ;; esac
  if k -n "$NS" exec "$name" -c agent -- test -e /var/run/wren/legacy-export >/dev/null 2>&1; then
    switched=$(( switched + 1 ))
  fi
done <<EOT
$pods
EOT
if [ "$kept" -ne 4 ]; then
  say_fail "$(( 4 - kept )) of the four agents that were in the middle of a run were restarted; only the one that calls the retired port was to go"
fi
available=$(k -n "$NS" get deploy wren-agent -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
if [ "${available:-0}" != "5" ]; then
  say_fail "wren-agent has ${available:-0} of 5 pods available"
fi

# 3. The cause and the symptom: no agent has the legacy export on, and
#    Hubble has seen no dropped connection to 9090 for ten seconds.
if [ "$switched" -ne 0 ]; then
  say_fail "an agent that calls the retired port is still running"
elif [ "$fail" -eq 0 ]; then
  quiet=0
  for _ in $(seq 1 8); do
    if ! hubble observe --verdict DROPPED --to-port 9090 --since 10s 2>/dev/null | grep 9090 >/dev/null; then
      quiet=1
      break
    fi
    sleep 3
  done
  if [ "$quiet" -ne 1 ]; then
    say_fail "Hubble still records dropped connections to port 9090"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the one agent that called the retired port is gone, the other four were never restarted, and the policy is as it was"

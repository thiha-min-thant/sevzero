#!/usr/bin/env bash
# Grades k8s/security/restricted-namespace. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster (every probe is a server-side
# dry run); stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - warn or audit only, or enforce at baseline
#   - labelling the namespace and leaving wren-agent's old pod running
#   - a template the policy refuses (the rollout hangs with no new pod)
#   - deleting wren-agent, scaling it to zero, or moving it elsewhere
#   - deleting and recreating the namespace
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

: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR" || exit 2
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
# from_manifest FILE JSONPATH: a field of an object as its manifest has it,
# read with a client-side dry run (nothing is created).
from_manifest() {
  kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null
}

SPEC='{.spec.template.spec'

# 1. The namespace is the one that was there, with the three labels.
line=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.labels.pod-security\.kubernetes\.io/enforce}{"|"}{.metadata.labels.pod-security\.kubernetes\.io/warn}{"|"}{.metadata.labels.pod-security\.kubernetes\.io/audit}{"|"}{.metadata.labels.pod-security\.kubernetes\.io/enforce-version}' 2>/dev/null)
IFS='|' read -r nonce enforce warn audit version <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "namespace $NS is not the one that was there (deleted and recreated, or missing)"
fi
if [ "$enforce" != "restricted" ]; then
  say_fail "pod-security.kubernetes.io/enforce is '${enforce:-unset}' on namespace $NS; asked for: restricted"
fi
if [ "$warn" != "restricted" ] || [ "$audit" != "restricted" ]; then
  say_fail "violations must also be warned about and audited at restricted (warn '${warn:-unset}', audit '${audit:-unset}')"
fi

# 2. The workloads: phoenix-api untouched, wren-agent the same Deployment
#    with the same image and command.
untouched phoenix-api "$NS" 1
line=$(k -n "$NS" get deploy wren-agent -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}{.spec.template.spec.containers[*].image}' 2>/dev/null)
IFS='|' read -r nonce replicas image <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment wren-agent is not the one that was deployed (recreated, moved or missing); fix its pod template in place"
elif [ "$replicas" != "1" ] || [ "$image" != "quay.io/curl/curl:8.22.0" ]; then
  say_fail "wren-agent's replicas or containers were changed (replicas ${replicas:-0}, images ${image:-none})"
else
  live=$(k -n "$NS" get deploy wren-agent -o jsonpath="$SPEC"'.containers[0].command[2]}' 2>/dev/null)
  reference=$(from_manifest manifests/20-wren-agent.yaml "$SPEC"'.containers[0].command[2]}')
  if [ -z "$reference" ]; then
    echo "check: could not read the reference command from the manifest" >&2
    exit 2
  fi
  if [ "$live" != "$reference" ]; then
    say_fail "wren-agent's command was changed; only its security settings were to change"
  fi
fi

# 3. The policy bites, and does not bite what complies. Server-side dry
#    runs: admission decides, nothing is stored.
if [ "$enforce" = "restricted" ]; then
  if k -n "$NS" run sev-probe-plain --image=registry.k8s.io/pause:3.10 --restart=Never --dry-run=server >/dev/null 2>&1; then
    say_fail "a pod with no securityContext at all would still be admitted to $NS"
  fi
  if ! out=$(k apply --dry-run=server -f probes/compliant-pod.yaml 2>&1); then
    say_fail "a pod that meets the restricted standard is refused in $NS: $(printf '%s\n' "$out" | head -n 1)"
  fi

  # 4. Enforcement only looks at pods as they are created. The pods that
  #    run now are evaluated by asking for the same level at another
  #    version, as a dry run: the API server answers with the violators.
  other=v1.25
  if [ "$version" = "$other" ]; then other=latest; fi
  verdict=$(k label --dry-run=server --overwrite namespace "$NS" "pod-security.kubernetes.io/enforce-version=$other" 2>&1)
  case "$verdict" in
    *'violate the new PodSecurity'*)
      say_fail "pods running in $NS would not be admitted under restricted: $(printf '%s\n' "$verdict" | grep -i '^warning' | sed -n 2p | sed 's/^[Ww]arning: //')" ;;
  esac
fi

# 5. Both can roll out: every replica is from the current template.
if [ "$fail" -eq 0 ]; then
  for d in phoenix-api wren-agent; do
    if ! rolled_out "$d" "$NS"; then
      say_fail "$d is not fully rolled out; if its new pods are refused, the ReplicaSet says why: kubectl -n $NS describe rs -l app=$d"
    fi
  done
  if ! k -n "$NS" logs deploy/wren-agent --tail=1 2>/dev/null | grep 'wren-agent: inventory sent' >/dev/null; then
    say_fail "wren-agent is not reporting"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: namespace $NS enforces, warns and audits at restricted, and both workloads run under it"

#!/usr/bin/env bash
# Grades k8s/supply-chain/only-known-registries. Exit 0 pass, 1 fail. One
# FAIL line per problem; stores nothing in the cluster (its probes are
# server-side dry runs); stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - a prefix without the slash (registry.k8s.io.example.org gets in)
#   - quay.io as a whole instead of quay.io/curl/
#   - a policy that looks at containers only (an init container gets in)
#   - a binding without a namespace selector (every namespace is closed), or
#     with the action Warn or Audit only (nothing is refused)
#   - a policy that refuses everything, the two registries included
#   - a NetworkPolicy, or removing the right to create Pods, instead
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
# admits NAMESPACE IMAGE: asks the API server whether it would create a Pod
# with that image there. A server-side dry run goes through admission and
# stores nothing. Prints "yes", or the server's refusal.
admits() {
  local out
  if out=$(kubectl --request-timeout=20s -n "$1" run "sev-probe-$RANDOM" --image="$2" --restart=Never --dry-run=server -o name 2>&1); then
    echo yes
  else
    printf '%s' "$out" | tr '\n' ' '
  fi
}
# admits_init IMAGE: the same question for a Pod in ledger whose container is
# allowed and whose init container uses IMAGE.
admits_init() {
  local out
  if out=$(kubectl --request-timeout=20s create --dry-run=server -o name -f - 2>&1 <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: sev-probe-init-$RANDOM
  namespace: ledger
spec:
  restartPolicy: Never
  initContainers:
    - name: first
      image: $1
  containers:
    - name: main
      image: registry.k8s.io/pause:3.10
EOF
  ); then
    echo yes
  else
    printf '%s' "$out" | tr '\n' ' '
  fi
}

untouched phoenix-api "$NS" 1
untouched phoenix-web "$NS" 1

# 1. The two objects that were asked for, bound to each other.
if ! k get validatingadmissionpolicy ledger-image-registries >/dev/null 2>&1; then
  say_fail "there is no ValidatingAdmissionPolicy ledger-image-registries (it is cluster-scoped: kubectl get validatingadmissionpolicies)"
fi
line=$(k get validatingadmissionpolicybinding ledger-image-registries -o jsonpath='{.spec.policyName}{"|"}{.spec.validationActions}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no ValidatingAdmissionPolicyBinding ledger-image-registries; a policy does nothing until a binding puts it into force"
else
  if [ "${line%%|*}" != "ledger-image-registries" ]; then
    say_fail "the binding ledger-image-registries names the policy '${line%%|*}'; it has to name ledger-image-registries"
  fi
  case "${line##*|}" in
    *'"Deny"'*) ;;
    *) say_fail "the binding's validationActions are ${line##*|}; without Deny a Pod that fails the policy is still created" ;;
  esac
fi

# 2. It behaves. Each probe asks the API server what it would do and stores
#    nothing. A new policy needs a few seconds, so the first refusal is
#    waited for.
if [ "$fail" -eq 0 ]; then
  refused=""
  for _ in $(seq 1 10); do
    refused=$(admits "$NS" docker.io/library/busybox:1.37)
    if [ "$refused" != "yes" ]; then break; fi
    sleep 3
  done
  if [ "$refused" = "yes" ]; then
    say_fail "a Pod with the image docker.io/library/busybox:1.37 is still admitted in $NS (kubectl -n $NS run t --image=docker.io/library/busybox:1.37 --dry-run=server)"
  else
    case "$refused" in
      *ledger-image-registries*) ;;
      *) say_fail "a Pod with an image from elsewhere is refused in $NS, but not by the policy ledger-image-registries: $refused" ;;
    esac
    for image in registry.k8s.io.example.org/pause:3.10 quay.io/other/curl:8.22.0 busybox; do
      if [ "$(admits "$NS" "$image")" = "yes" ]; then
        say_fail "a Pod with the image $image is admitted in $NS; only images that begin with registry.k8s.io/ or quay.io/curl/ may be"
      fi
    done
    if [ "$(admits_init docker.io/library/busybox:1.37)" = "yes" ]; then
      say_fail "a Pod in $NS whose init container uses docker.io/library/busybox:1.37 is admitted; init containers run images too"
    fi
    for image in registry.k8s.io/pause:3.10 quay.io/curl/curl:8.22.0; do
      answer=$(admits "$NS" "$image")
      if [ "$answer" != "yes" ]; then
        say_fail "a Pod with the image $image is refused in $NS, and it comes from one of the two registries: $answer"
      fi
    done
    answer=$(admits_init quay.io/curl/curl:8.22.0)
    if [ "$answer" != "yes" ]; then
      say_fail "a Pod in $NS whose init container uses quay.io/curl/curl:8.22.0 is refused: $answer"
    fi
    for other in default kube-system; do
      answer=$(admits "$other" docker.io/library/busybox:1.37)
      if [ "$answer" != "yes" ]; then
        say_fail "namespace $other is affected as well: a Pod with docker.io/library/busybox:1.37 is refused there ($answer); the binding applies the policy to $NS only"
      fi
    done
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: in ledger the API server admits Pods whose images begin with registry.k8s.io/ or quay.io/curl/ and refuses all others, init containers included; other namespaces are as they were"

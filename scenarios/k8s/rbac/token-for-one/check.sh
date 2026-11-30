#!/usr/bin/env bash
# Grades k8s/rbac/token-for-one. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - switching the account back to handing every pod a token (phoenix-web
#     gets one again at its next restart)
#   - a Secret of type kubernetes.io/service-account-token mounted into the
#     reporter: a token that does not expire
#   - another account for the reporter, or more rights for this one
#   - editing phoenix-web, or recreating the reporter or the account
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
# live_pod APP: the name of the one pod with that app label that is not being
# deleted; nothing unless there is exactly one. kubectl logs deploy/NAME may
# pick a pod that a rollout has just replaced and that has not gone yet.
live_pod() {
  local pods
  pods=$(k -n "$NS" get pods -l "app=$1" -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep '^|' | cut -d'|' -f2)
  if [ "$(printf '%s\n' "$pods" | grep -c .)" -eq 1 ]; then
    printf '%s' "$pods"
  fi
}

C='{.spec.template.spec.containers[0]'
ACCOUNT=system:serviceaccount:$NS:phoenix
TOKEN_DIR=/var/run/secrets/kubernetes.io/serviceaccount

# can_i ARGS...: yes or no, as the API server answers for the account.
can_i() {
  local out
  out=$(k auth can-i "$@" --as="$ACCOUNT" 2>/dev/null) || true
  echo "${out:-no}"
}
# default_mounts: where the API server would mount things in a new Pod that
# runs under the account and asks for nothing. A server-side dry run goes
# through admission, which is where the token volume is added, and stores
# nothing. Prints the mount paths; fails if the server could not be asked.
default_mounts() {
  kubectl --request-timeout=20s create --dry-run=server -o jsonpath='{.spec.containers[*].volumeMounts[*].mountPath}' -f - 2>/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: sev-probe-$RANDOM
  namespace: $NS
spec:
  serviceAccountName: phoenix
  restartPolicy: Never
  containers:
    - name: probe
      image: registry.k8s.io/pause:3.10
EOF
}

# 1. Collateral: phoenix-web, and the account as the hardening left it.
untouched phoenix-web "$NS" 1
line=$(k -n "$NS" get serviceaccount phoenix -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.automountServiceAccountToken}' 2>/dev/null)
auto=${line##*|}
if [ "${line%%|*}" != "$SEV_NONCE" ]; then
  say_fail "ServiceAccount phoenix is not the one that was there (recreated or missing); it was not to be changed"
elif [ "$auto" != "false" ]; then
  say_fail "the account phoenix hands a token to every pod again (automountServiceAccountToken is ${auto:-unset}, it was false): phoenix-web never calls the API and gets one at its next restart"
elif ! mounts=$(default_mounts); then
  say_fail "could not ask the API server what a new Pod of the account would get mounted (a server-side dry run); run the check again"
else
  case " $mounts " in
    *" $TOKEN_DIR "*) say_fail "a new Pod that runs under phoenix and asks for nothing would get a token mounted at $TOKEN_DIR" ;;
  esac
fi

# 2. What the account may do: what it could before, and nothing more.
for verb in get list; do
  if [ "$(can_i "$verb" pods -n "$NS")" != "yes" ]; then
    say_fail "the account phoenix can no longer $verb pods in $NS; its Role and RoleBinding were not to be changed"
  fi
done
too_much() {
  local label=$1
  shift
  if [ "$(can_i "$@")" = "yes" ]; then
    say_fail "too much: the account phoenix can now $label; the reporter needed its token back, not more rights"
  fi
}
too_much "watch pods in $NS"              watch pods -n "$NS"
too_much "delete pods in $NS"             delete pods -n "$NS"
too_much "read Secrets in $NS"            get secrets -n "$NS"
too_much "create tokens for accounts"     create serviceaccounts --subresource=token -n "$NS"
too_much "list pods in every namespace"   list pods --all-namespaces
too_much "do anything in $NS (wildcard)"  '*' '*' -n "$NS"

# 3. No token that does not expire.
if ! secrets=$(k -n "$NS" get secrets -o jsonpath='{range .items[*]}{.type}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null); then
  say_fail "could not list the Secrets of $NS; run the check again"
else
  forever=$(printf '%s\n' "$secrets" | grep '^kubernetes.io/service-account-token|' | cut -d'|' -f2 | tr '\n' ' ')
  if [ -n "${forever% }" ]; then
    say_fail "$NS holds a ServiceAccount token that does not expire (Secret ${forever% }); the reporter gets the short-lived token that the kubelet mounts and renews"
  fi
fi

# 4. The reporter: the same Deployment, container and account.
line=$(k -n "$NS" get deploy phoenix-reporter -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}{.spec.template.spec.containers[*].name}{"|"}{.spec.template.spec.containers[*].image}{"|"}{.spec.template.spec.serviceAccountName}' 2>/dev/null)
IFS='|' read -r nonce replicas names images runs_as <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-reporter is not the one that was deployed (recreated or missing); edit it in place"
else
  if [ "$replicas" != "1" ] || [ "$names" != "reporter" ] || [ "$images" != "quay.io/curl/curl:8.22.0" ]; then
    say_fail "phoenix-reporter must keep its one container with its image, and one replica (containers: ${names:-none}; images: ${images:-none}; replicas: ${replicas:-0})"
  fi
  live=$(k -n "$NS" get deploy phoenix-reporter -o jsonpath="$C"'.command[2]}' 2>/dev/null)
  reference=$(from_manifest manifests/10-phoenix-reporter.yaml "$C"'.command[2]}')
  if [ -z "$reference" ]; then
    echo "check: could not read the reference command of phoenix-reporter from the manifest" >&2
    exit 2
  fi
  if [ "$live" != "$reference" ]; then
    say_fail "the command of phoenix-reporter was changed; only what its pod gets mounted is to change"
  fi
  if [ "$runs_as" != "phoenix" ]; then
    say_fail "phoenix-reporter runs under ServiceAccount '${runs_as:-default}'; it keeps the account phoenix, which has the rights it needs"
  fi
fi

# 5. It behaves: the reporter is answered, and phoenix-web holds no token.
if [ "$fail" -eq 0 ]; then
  for name in phoenix-reporter phoenix-web; do
    if ! rolled_out "$name" "$NS"; then
      say_fail "$name has not finished rolling out (kubectl -n $NS get pods)"
    fi
  done
fi
if [ "$fail" -eq 0 ]; then
  # Each from the pod that runs now, not from one a rollout is still removing.
  seen=""
  for _ in 1 2 3 4 5 6 7 8; do
    pod=$(live_pod phoenix-reporter)
    if [ -n "$pod" ]; then
      seen=$(k -n "$NS" logs "$pod" --tail=1 2>/dev/null | cut -d' ' -f2-)
    fi
    if [ "$seen" = "list pods in ledger: http 200" ]; then break; fi
    sleep 3
  done
  if [ "$seen" != "list pods in ledger: http 200" ]; then
    say_fail "phoenix-reporter is still not answered; it logs: ${seen:-nothing}"
  fi
  pod=$(live_pod phoenix-web)
  seen=""
  mounted=""
  if [ -n "$pod" ]; then
    seen=$(k -n "$NS" logs "$pod" --tail=1 2>/dev/null | cut -d' ' -f2-)
    mounted=$(k -n "$NS" get pod "$pod" -o jsonpath='{.spec.containers[*].volumeMounts[*].mountPath}' 2>/dev/null)
  fi
  case " $mounted " in
    *" $TOKEN_DIR "*) say_fail "phoenix-web's pod has an API token mounted at $TOKEN_DIR; it never calls the API" ;;
    *)
      if [ "$seen" != "serving; api token absent" ]; then
        say_fail "phoenix-web does not report that it runs without a token; it logs: ${seen:-nothing}"
      fi
      ;;
  esac
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-reporter asks for its token in its own pod spec and lists pods again; the account still hands out none, and phoenix-web has none"

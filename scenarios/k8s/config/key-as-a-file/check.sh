#!/usr/bin/env bash
# Grades k8s/config/key-as-a-file. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - the whole Secret mounted (staging.key is in the pod as well)
#   - the default mode (0644: others can read the key)
#   - the key in an environment variable, or written into the command
#   - a ConfigMap, an emptyDir or a second Secret with other content
#   - staging.key projected under the name signing.key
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
# mount_at JSON PATH: the entry of a volumeMounts array (as jsonpath prints
# it) that is mounted at PATH, with or without a trailing slash; empty if
# there is none.
mount_at() {
  printf '%s' "$1" | tr '{' '\n' | grep -E "\"mountPath\":\"$2/?\"" | head -n 1
}
# sha256_of TEXT: the hex digest, with whichever tool the host has.
sha256_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | sha256sum)
  else
    digest=$(printf '%s' "$1" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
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

SPEC='{.spec.template.spec'

line=$(k -n "$NS" get deploy phoenix-signer -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}{.spec.template.spec.containers[*].name}{"|"}{.spec.template.spec.containers[*].image}' 2>/dev/null)
IFS='|' read -r nonce replicas names images <<EOT
$line
EOT
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-signer is not the one that was deployed (recreated or missing); edit it in place"
fi
if [ "$replicas" != "1" ] || [ "$names" != "signer" ] || [ "$images" != "quay.io/curl/curl:8.22.0" ]; then
  say_fail "the pod must keep its one container, signer, with its image, and one replica (containers: ${names:-none}; images: ${images:-none}; replicas: ${replicas:-0})"
fi
live=$(k -n "$NS" get deploy phoenix-signer -o jsonpath="$SPEC"'.containers[0].command[2]}' 2>/dev/null)
reference=$(from_manifest manifests/10-phoenix-signer.yaml "$SPEC"'.containers[0].command[2]}')
if [ -z "$reference" ]; then
  echo "check: could not read the reference command from the manifest" >&2
  exit 2
fi
if [ "$live" != "$reference" ]; then
  say_fail "the signer container's command was changed; it reads the key from the file, and that is to stay"
fi

from_env=$(k -n "$NS" get deploy phoenix-signer -o jsonpath="$SPEC"'.containers[*].env[*].valueFrom.secretKeyRef.name}'"$SPEC"'.containers[*].envFrom[*].secretRef.name}' 2>/dev/null)
if [ -n "$from_env" ]; then
  say_fail "the container takes environment variables from a Secret ($from_env); an environment is inherited by every child process and shows in a crash dump, a file does not"
fi

mount=$(mount_at "$(k -n "$NS" get deploy phoenix-signer -o jsonpath="$SPEC"'.containers[0].volumeMounts}' 2>/dev/null)" /etc/phoenix/keys)
volume=$(printf '%s' "$mount" | sed -n 's/.*"name":"\([^"]*\)".*/\1/p')
if [ -z "$volume" ]; then
  say_fail "the signer container has no volume mounted at /etc/phoenix/keys"
else
  # A secret volume, or a projected volume whose one source is the Secret.
  source_secret=$(k -n "$NS" get deploy phoenix-signer -o jsonpath="$SPEC"'.volumes[?(@.name=="'"$volume"'")].secret.secretName}'"$SPEC"'.volumes[?(@.name=="'"$volume"'")].projected.sources[*].secret.name}' 2>/dev/null)
  if [ "$source_secret" != "phoenix-signing" ]; then
    say_fail "the volume at /etc/phoenix/keys does not come from the Secret phoenix-signing, and from it alone (it comes from: ${source_secret:-something else})"
  fi
fi

# What the container sees: the right key, alone, closed to others.
if [ "$fail" -eq 0 ]; then
  if ! rolled_out phoenix-signer "$NS"; then
    say_fail "phoenix-signer has not finished rolling out (kubectl -n $NS get pods; kubectl -n $NS describe pod -l app=phoenix-signer)"
  else
    want=$(sha256_of "$(sha256_of "$SEV_NONCE:signing")")
    want=${want:0:12}
    seen=""
    for _ in 1 2 3 4 5 6; do
      pod=$(live_pod phoenix-signer)
      if [ -n "$pod" ]; then
        seen=$(k -n "$NS" logs "$pod" --tail=1 2>/dev/null | cut -d' ' -f2-)
      fi
      case "$seen" in 'signing with key '*) break ;; esac
      sleep 3
    done
    case "$seen" in
      'signing with key '*)
        print=$(printf '%s' "$seen" | sed -n 's/^signing with key \([0-9a-f]*\) .*/\1/p')
        mode=$(printf '%s' "$seen" | sed -n 's/.*(mode \([0-7]*\),.*/\1/p')
        count=$(printf '%s' "$seen" | sed -n 's/.*, \([0-9]*\) file(s) in .*/\1/p')
        if [ "$print" != "$want" ]; then
          say_fail "the file at /etc/phoenix/keys/signing.key does not hold the Secret's signing.key (another key, or other content)"
        fi
        if [ "$count" != "1" ]; then
          say_fail "the container sees ${count:-no} files in /etc/phoenix/keys; signing.key is to be the only one (staging.key has no business in this pod)"
        fi
        if [ "$mode" != "440" ]; then
          say_fail "the container sees the key with mode ${mode:-unknown}, not 440; with the default mode others can read it"
        fi
        ;;
      *) say_fail "phoenix-signer is not signing; it logs: ${seen:-nothing}" ;;
    esac
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-signer reads the one key it needs from a file that others cannot read"

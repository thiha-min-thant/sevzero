#!/usr/bin/env bash
# Builds the broken environment for k8s/control-plane/pending-forever: one
# flag of the kube-scheduler's static pod manifest names a kubeconfig that
# does not exist, so the scheduler exits at start, and a Deployment created
# afterwards stays Pending with no events. Runs on the host with kubectl
# only, written for bash 3.2; the file on the node is edited by a pod.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
DEADLINE=$(( $(date +%s) + 270 ))
budget() {
  local want=$1 left
  left=$(( DEADLINE - $(date +%s) ))
  if [ "$left" -lt 1 ]; then left=1; fi
  if [ "$left" -lt "$want" ]; then echo "$left"; else echo "$want"; fi
}
k() { kubectl --request-timeout=60s "$@"; }
mark() { echo "setup: +$SECONDS""s $*"; }
die() {
  echo "setup: $*" >&2
  kubectl --request-timeout=10s -n "$NS" get all >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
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

NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}') || die "could not read the node's name"
[ -n "$NODE" ] || die "the cluster has no node"
SCHEDULER=kube-scheduler-$NODE
# on_node SCRIPT: runs SCRIPT with sh, as root, in a pod on the node that has
# the node's /etc/kubernetes at /host/etc/kubernetes, prints what it printed
# and is true if it exited 0. The pod names its node itself, so it needs no
# scheduler; it is deleted afterwards. The manifest goes to kubectl through a
# pipe: this script's own standard input is never read.
on_node() {
  local name=wren-node-edit phase="" i=0
  k -n kube-system delete pod "$name" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  {
    cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $name
  namespace: kube-system
spec:
  nodeName: $NODE
  restartPolicy: Never
  tolerations:
    - operator: Exists
  containers:
    - name: edit
      image: quay.io/curl/curl:8.22.0
      securityContext:
        runAsUser: 0
      command: ["sh", "-c"]
      args:
        - |
EOF
    printf '%s\n' "$1" | sed 's/^/          /'
    cat <<EOF
      volumeMounts:
        - name: kubernetes
          mountPath: /host/etc/kubernetes
  volumes:
    - name: kubernetes
      hostPath:
        path: /etc/kubernetes
EOF
  } | k apply -f - >/dev/null || return 1
  while [ "$i" -lt 60 ]; do
    phase=$(k -n kube-system get pod "$name" -o jsonpath='{.status.phase}' 2>/dev/null) || true
    case "$phase" in Succeeded|Failed) break ;; esac
    sleep 2
    i=$(( i + 1 ))
  done
  k -n kube-system logs "$name" 2>/dev/null || true
  k -n kube-system delete pod "$name" --wait=true >/dev/null 2>&1 || true
  [ "$phase" = "Succeeded" ]
}

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"

# What the scheduler was started with, before anything is touched. check.sh
# compares the running scheduler's flags with this, so a repair has to put
# the manifest back and cannot work around it. The mark pairs the flags with
# the session nonce.
original=$(k -n kube-system get pod "$SCHEDULER" -o jsonpath='{.spec.containers[0].command}') || die "could not read the scheduler's flags"
case "$original" in
  *'"--kubeconfig=/etc/kubernetes/scheduler.conf"'*) ;;
  *) die "the scheduler does not have the flags this scenario expects: $original" ;;
esac
k annotate namespace "$NS" "ledger.internal/instance=$SEV_NONCE" \
  "ledger.internal/scheduler=$(sha256_of "$SEV_NONCE:$original")" --overwrite >/dev/null \
  || die "could not mark the namespace"

# The injection: scheduler.conf becomes scheduler.config. The quoted text is
# a script for the pod's shell, so its variables are not for this one.
# shellcheck disable=SC2016
on_node '
set -e
manifest=/host/etc/kubernetes/manifests/kube-scheduler.yaml
grep -q -- "--kubeconfig=/etc/kubernetes/scheduler.conf\$" "$manifest"
cp -p "$manifest" /host/etc/kubernetes/.kube-scheduler.yaml.new
sed "s#--kubeconfig=/etc/kubernetes/scheduler.conf\$#--kubeconfig=/etc/kubernetes/scheduler.config#" "$manifest" > /host/etc/kubernetes/.kube-scheduler.yaml.new
mv /host/etc/kubernetes/.kube-scheduler.yaml.new "$manifest"
grep -- "--kubeconfig=" "$manifest"
' >/dev/null || die "could not edit the scheduler's manifest on the node"

# The kubelet restarts the static pod with the new flag; wait until it has
# started and exited at least once.
down=0
line=""
for _ in $(seq 1 40); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  # The mirror pod is gone for a moment while the kubelet replaces it; a
  # failed read is not an error here.
  line=$(k -n kube-system get pod "$SCHEDULER" -o jsonpath='{.spec.containers[0].command}{"|"}{.status.containerStatuses[0].ready}{"|"}{.status.containerStatuses[0].state.terminated.exitCode}{.status.containerStatuses[0].lastState.terminated.exitCode}' 2>/dev/null) || true
  case "$line" in
    *scheduler.config*'|false|'?*) down=1; break ;;
  esac
  sleep 3
done
[ "$down" -eq 1 ] || die "the scheduler did not stop on the changed flag (last seen: ${line:-nothing})"
mark "the scheduler exits at start"

# The symptom: a release that nobody places.
k apply -f manifests/10-phoenix-api.yaml >/dev/null || die "could not apply phoenix-api"
# The nonce on the Deployment lets check.sh tell the deployed object from a
# recreated look-alike; this is its only update, so metadata.generation is 2.
k -n "$NS" annotate deploy phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag phoenix-api"
stuck=0
for _ in $(seq 1 20); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  # grep -c prints 0 and fails when nothing matches; that is an answer.
  unplaced=$(k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.spec.nodeName}{"|"}{.status.phase}{"\n"}{end}' 2>/dev/null | grep -c '^|Pending$') || true
  if [ "$unplaced" = "2" ]; then stuck=$(( stuck + 1 )); else stuck=0; fi
  if [ "$stuck" -ge 3 ]; then break; fi
  sleep 3
done
[ "$stuck" -ge 3 ] || die "phoenix-api's pods are not staying Pending without a node"
mark "two pods Pending, no events, no scheduler"

#!/usr/bin/env bash
# Reference fix for k8s/control-plane/pending-forever: the flag in the
# scheduler's static pod manifest names the file that exists again. A person
# does this with an editor on the node; this script, which has kubectl only,
# does it from a pod that names its node itself (nothing schedules pods yet).
# Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger
k() { kubectl --request-timeout=60s "$@"; }
NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}')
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

# The quoted text is a script for the pod's shell, so its variables are not
# for this one.
# shellcheck disable=SC2016
on_node '
set -e
manifest=/host/etc/kubernetes/manifests/kube-scheduler.yaml
grep -q -- "--kubeconfig=/etc/kubernetes/scheduler.config\$" "$manifest"
cp -p "$manifest" /host/etc/kubernetes/.kube-scheduler.yaml.new
sed "s#--kubeconfig=/etc/kubernetes/scheduler.config\$#--kubeconfig=/etc/kubernetes/scheduler.conf#" "$manifest" > /host/etc/kubernetes/.kube-scheduler.yaml.new
mv /host/etc/kubernetes/.kube-scheduler.yaml.new "$manifest"
grep -- "--kubeconfig=" "$manifest"
'

# The kubelet notices the changed file and starts the scheduler again.
for _ in $(seq 1 40); do
  ready=$(k -n kube-system get pod "$SCHEDULER" -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null || true)
  if [ "$ready" = "true" ]; then
    break
  fi
  sleep 3
done
kubectl -n "$NS" rollout status deploy/phoenix-api --timeout=90s

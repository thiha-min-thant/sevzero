#!/usr/bin/env bash
# Reference fix for k8s/security/cis-apiserver-hardening: removes the
# wren-anon-leak ClusterRoleBinding/ClusterRole, sets --anonymous-auth=false
# and --profiling=false in kube-apiserver.yaml, waits for kube-apiserver to
# reload, and confirms wren-audit-probe receives HTTP 401. Used only by
# sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
WREN_NS=wren
k() { kubectl --request-timeout=60s "$@"; }

NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}')
APISERVER="kube-apiserver-$NODE"

wait_apiserver() {
  local want1=$1 want2=$2 ready flags live
  for _ in $(seq 1 60); do
    live=$(kubectl --request-timeout=5s get --raw /readyz 2>/dev/null || true)
    if [ "$live" = "ok" ]; then
      ready=$(kubectl --request-timeout=5s -n kube-system get pod "$APISERVER" -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null || true)
      flags=$(kubectl --request-timeout=5s -n kube-system get pod "$APISERVER" -o jsonpath='{.spec.containers[0].command}' 2>/dev/null || true)
      if [ "$ready" = "true" ]; then
        case "$flags" in
          *"$want1"*)
            case "$flags" in
              *"$want2"*) return 0 ;;
            esac
            ;;
        esac
      fi
    fi
    sleep 2
  done
  echo "solution: timed out waiting for $APISERVER with $want1 and $want2" >&2
  return 1
}

# 1. Remove the anonymous RBAC grant.
k delete clusterrolebinding wren-anon-leak --ignore-not-found >/dev/null
k delete clusterrole wren-anon-leak --ignore-not-found >/dev/null

# 2. Harden kube-apiserver.yaml on the control-plane node.
name=wren-node-edit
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
          set -eu
          manifest=/host/etc/kubernetes/manifests/kube-apiserver.yaml
          cp -p "\$manifest" /host/etc/kubernetes/.kube-apiserver.yaml.new
          sed \
            -e 's/--anonymous-auth=true/--anonymous-auth=false/' \
            -e 's/--profiling=true/--profiling=false/' \
            "\$manifest" > /host/etc/kubernetes/.kube-apiserver.yaml.new
          mv /host/etc/kubernetes/.kube-apiserver.yaml.new "\$manifest"
      volumeMounts:
        - name: kubernetes
          mountPath: /host/etc/kubernetes
  volumes:
    - name: kubernetes
      hostPath:
        path: /etc/kubernetes
EOF
} | k apply -f - >/dev/null

for _ in $(seq 1 30); do
  phase=$(kubectl --request-timeout=5s -n kube-system get pod "$name" -o jsonpath='{.status.phase}' 2>/dev/null || true)
  case "$phase" in
    Succeeded) break ;;
    Failed)
      kubectl --request-timeout=5s -n kube-system logs "$name" >&2 || true
      exit 1
      ;;
  esac
  sleep 2
done

wait_apiserver '--anonymous-auth=false' '--profiling=false'
k -n kube-system delete pod "$name" --ignore-not-found --wait=true >/dev/null 2>&1 || true

# 3. Wait for wren-audit-probe to log HTTP 401.
for _ in $(seq 1 20); do
  if k -n "$WREN_NS" logs deploy/wren-audit-probe --tail=1 2>/dev/null | grep 'unauth_configmaps=401 unauth_secrets=401' >/dev/null; then
    exit 0
  fi
  sleep 2
done
echo "solution: timed out waiting for wren-audit-probe to log 401" >&2
exit 1

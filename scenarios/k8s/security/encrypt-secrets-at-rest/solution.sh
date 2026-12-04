#!/usr/bin/env bash
# Reference solution for k8s/security/encrypt-secrets-at-rest: writes an
# EncryptionConfiguration (aescbc + identity fallback) on the control-plane
# node, wires --encryption-provider-config and its hostPath mount into
# kube-apiserver.yaml, waits for kube-apiserver to reload, and re-encrypts
# ledger/ledger-db-creds in place. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger
k() { kubectl --request-timeout=60s "$@"; }

NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}')
APISERVER="kube-apiserver-$NODE"

wait_apiserver() {
  local want_flag=$1 i ready flags live
  for i in $(seq 1 60); do
    live=$(kubectl --request-timeout=5s get --raw /readyz 2>/dev/null || true)
    if [ "$live" = "ok" ]; then
      ready=$(kubectl --request-timeout=5s -n kube-system get pod "$APISERVER" -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null || true)
      flags=$(kubectl --request-timeout=5s -n kube-system get pod "$APISERVER" -o jsonpath='{.spec.containers[0].command}' 2>/dev/null || true)
      if [ "$ready" = "true" ]; then
        case "$flags" in
          *"$want_flag"*) return 0 ;;
        esac
      fi
    fi
    sleep 2
  done
  echo "solution: timed out waiting for $APISERVER with $want_flag (i=${i:-0})" >&2
  return 1
}

enc_key=$(head -c 32 /dev/urandom | base64 | tr -d '\r\n')

# Edit files on the node from a short-lived root pod; clean it up once
# kube-apiserver has reloaded.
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
          mkdir -p /host/etc/kubernetes/enc
          cat > /host/etc/kubernetes/enc/encryption-config.yaml <<'ENC'
          apiVersion: apiserver.config.k8s.io/v1
          kind: EncryptionConfiguration
          resources:
            - resources:
                - secrets
              providers:
                - aescbc:
                    keys:
                      - name: key1
                        secret: $enc_key
                - identity: {}
          ENC
          chmod 600 /host/etc/kubernetes/enc/encryption-config.yaml
          manifest=/host/etc/kubernetes/manifests/kube-apiserver.yaml
          cp -p "\$manifest" /host/etc/kubernetes/.kube-apiserver.yaml.new
          awk '
            /^    - kube-apiserver\$/ {
              print
              print "    - --encryption-provider-config=/etc/kubernetes/enc/encryption-config.yaml"
              next
            }
            /^    volumeMounts:\$/ {
              print
              print "    - mountPath: /etc/kubernetes/enc"
              print "      name: enc"
              print "      readOnly: true"
              next
            }
            /^  volumes:\$/ {
              print
              print "  - hostPath:"
              print "      path: /etc/kubernetes/enc"
              print "      type: DirectoryOrCreate"
              print "    name: enc"
              next
            }
            { print }
          ' "\$manifest" > /host/etc/kubernetes/.kube-apiserver.yaml.new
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

# Wait briefly for the edit pod to finish or kube-apiserver to begin reloading.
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

wait_apiserver '--encryption-provider-config=/etc/kubernetes/enc/encryption-config.yaml'
k -n kube-system delete pod "$name" --ignore-not-found --wait=true >/dev/null 2>&1 || true

# Re-encrypt the existing Secret in place while keeping its UID and data intact.
k -n "$NS" get secret ledger-db-creds -o json | k replace -f - >/dev/null

#!/usr/bin/env bash
# Reference solution for k8s/security/apiserver-audit-log: writes an
# audit.k8s.io/v1 Policy at /etc/kubernetes/audit/policy.yaml, wires the five
# audit flags and hostPath mounts into kube-apiserver.yaml, waits for
# kube-apiserver to reload, and waits for live audit entries. Used only by
# sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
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
          mkdir -p /host/etc/kubernetes/audit /host/var/log/kubernetes/audit
          cat > /host/etc/kubernetes/audit/policy.yaml <<'POL'
          apiVersion: audit.k8s.io/v1
          kind: Policy
          omitStages:
            - "RequestReceived"
          rules:
            - level: RequestResponse
              namespaces: ["ledger"]
              resources:
                - group: ""
                  resources: ["secrets"]
            - level: Metadata
              namespaces: ["ledger"]
              resources:
                - group: ""
                  resources: ["pods"]
            - level: None
              namespaces: ["ledger"]
              resources:
                - group: ""
                  resources: ["configmaps"]
            - level: None
          POL
          chmod 644 /host/etc/kubernetes/audit/policy.yaml
          manifest=/host/etc/kubernetes/manifests/kube-apiserver.yaml
          cp -p "\$manifest" /host/etc/kubernetes/.kube-apiserver.yaml.new
          awk '
            /^    - kube-apiserver\$/ {
              print
              print "    - --audit-policy-file=/etc/kubernetes/audit/policy.yaml"
              print "    - --audit-log-path=/var/log/kubernetes/audit/audit.log"
              print "    - --audit-log-maxage=30"
              print "    - --audit-log-maxbackup=10"
              print "    - --audit-log-maxsize=100"
              next
            }
            /^    volumeMounts:\$/ {
              print
              print "    - mountPath: /etc/kubernetes/audit"
              print "      name: audit-policy"
              print "      readOnly: true"
              print "    - mountPath: /var/log/kubernetes/audit"
              print "      name: audit-log"
              next
            }
            /^  volumes:\$/ {
              print
              print "  - hostPath:"
              print "      path: /etc/kubernetes/audit"
              print "      type: DirectoryOrCreate"
              print "    name: audit-policy"
              print "  - hostPath:"
              print "      path: /var/log/kubernetes/audit"
              print "      type: DirectoryOrCreate"
              print "    name: audit-log"
              next
            }
            { print }
          ' "\$manifest" > /host/etc/kubernetes/.kube-apiserver.yaml.new
          mv /host/etc/kubernetes/.kube-apiserver.yaml.new "\$manifest"
      volumeMounts:
        - name: kubernetes
          mountPath: /host/etc/kubernetes
        - name: var-log
          mountPath: /host/var/log
  volumes:
    - name: kubernetes
      hostPath:
        path: /etc/kubernetes
    - name: var-log
      hostPath:
        path: /var/log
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

wait_apiserver '--audit-policy-file=/etc/kubernetes/audit/policy.yaml'
k -n kube-system delete pod "$name" --ignore-not-found --wait=true >/dev/null 2>&1 || true

# Wait for at least one live audit cycle from wren-probe to hit audit.log.
reader_pod=$(k -n wren get pods -l app=wren-log-reader -o jsonpath='{.items[0].metadata.name}')
for _ in $(seq 1 15); do
  if k -n wren exec "$reader_pod" -- tail -n 200 /audit/audit.log 2>/dev/null | grep 'ledger-audit-target' >/dev/null; then
    break
  fi
  sleep 2
done

#!/usr/bin/env bash
# Reference solution for k8s/networking/fix-node-route-drop:
# Removes only the stray /32 blackhole route for phoenix-api's pod IP on the
# control-plane node, leaving 198.51.100.0/24 and worker pod CIDR routes intact.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
k() { kubectl --request-timeout=60s "$@"; }

cp_node=$(k get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[0].metadata.name}')
api_pod_ip=$(k -n ledger get pods -l app=phoenix-api --field-selector=status.phase=Running -o jsonpath='{.items[0].status.podIP}')

helper=wren-route-fix
k -n kube-system delete pod "$helper" --ignore-not-found --wait=true >/dev/null 2>&1 || true
cat <<EOF | k apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: $helper
  namespace: kube-system
spec:
  nodeName: $cp_node
  hostNetwork: true
  restartPolicy: Never
  tolerations:
    - operator: Exists
  containers:
    - name: net
      image: registry.k8s.io/e2e-test-images/agnhost:2.57
      imagePullPolicy: IfNotPresent
      securityContext:
        runAsUser: 0
        capabilities:
          add: ["NET_ADMIN"]
      command: ["/bin/sh", "-c"]
      args:
        - |
          set -e
          ip route del blackhole ${api_pod_ip}/32
EOF

phase=""
for _ in $(seq 1 30); do
  phase=$(k -n kube-system get pod "$helper" -o jsonpath='{.status.phase}' 2>/dev/null) || true
  case "$phase" in Succeeded|Failed) break ;; esac
  sleep 2
done
k -n kube-system delete pod "$helper" --wait=true >/dev/null 2>&1 || true
[ "$phase" = "Succeeded" ] || { echo "solution: $helper failed (phase=$phase)" >&2; exit 1; }

for _ in $(seq 1 20); do
  if [ "$(k -n ledger logs deploy/phoenix-web --tail=3 2>/dev/null | grep -cE 'api=ok\(phoenix-api-[a-z0-9-]+\) archive=ok\(phoenix-archive-[a-z0-9-]+\)$' || true)" -eq 3 ]; then
    exit 0
  fi
  sleep 2
done
echo "solution: phoenix-web did not reach both phoenix-api and phoenix-archive in time" >&2
exit 1

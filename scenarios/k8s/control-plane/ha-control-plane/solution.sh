#!/usr/bin/env bash
# Reference fix for k8s/control-plane/ha-control-plane.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_CLUSTER:?SEV_CLUSTER must be set}"

CP3="${SEV_CLUSTER}-control-plane3"
KCM3="kube-controller-manager-${CP3}"
MANIFEST="/etc/kubernetes/manifests/kube-controller-manager.yaml"

k() { kubectl --request-timeout=20s "$@"; }

docker exec "$CP3" bash -c "sed 's|--kubeconfig=/etc/kubernetes/controller-manager\.config|--kubeconfig=/etc/kubernetes/controller-manager.conf|g' '$MANIFEST' > /etc/kubernetes/kube-controller-manager.yaml.tmp && mv /etc/kubernetes/kube-controller-manager.yaml.tmp '$MANIFEST'" </dev/null

# Wait for kubelet to recreate kube-controller-manager on control-plane3 and report Ready.
deadline=$(($(date +%s) + 120))
while [ "$(date +%s)" -lt "$deadline" ]; do
  line=$(k -n kube-system get pod "$KCM3" -o jsonpath='{.status.containerStatuses[0].ready}{"|"}{.spec.containers[0].command}' 2>/dev/null || true)
  case "$line" in
    'true|'*'--kubeconfig=/etc/kubernetes/controller-manager.conf'*)
      exit 0
      ;;
  esac
  sleep 3
done

echo "solution: $KCM3 did not return to Ready in time (last=${line:-unset})" >&2
exit 1

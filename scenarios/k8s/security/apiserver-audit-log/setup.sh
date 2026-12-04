#!/usr/bin/env bash
# Prepares the starting state for k8s/security/apiserver-audit-log:
# creates /etc/kubernetes/audit and /var/log/kubernetes/audit on the node,
# deploys wren-probe (polling Secret, ConfigMap, and pods in ledger) and a
# standing read-only wren-log-reader in namespace wren. kube-apiserver starts
# with no audit flags configured. Runs on the host with kubectl only, bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
WREN_NS=wren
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
  kubectl --request-timeout=10s -n "$WREN_NS" get all >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}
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
APISERVER="kube-apiserver-$NODE"

on_node() {
  local name=wren-node-seed phase="" i=0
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
    - name: seed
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

kubectl -n kube-system wait --for=condition=Ready "pod/$APISERVER" --timeout="$(budget 120)s" >/dev/null || die "apiserver pod $APISERVER is not ready"
flags=$(k -n kube-system get pod "$APISERVER" -o jsonpath='{.spec.containers[0].command}') || die "could not read $APISERVER flags"
case "$flags" in
  *--audit-policy-file*|*--audit-log-path*) die "$APISERVER already has audit flags configured" ;;
esac

# Prepare audit directories on the control-plane node.
on_node '
set -eu
mkdir -p /host/etc/kubernetes/audit /host/var/log/kubernetes/audit
chmod 755 /host/etc/kubernetes/audit /host/var/log/kubernetes/audit
rm -f /host/etc/kubernetes/audit/policy.yaml /host/var/log/kubernetes/audit/audit.log
' >/dev/null || die "could not create audit directories on $NODE"
mark "audit directories prepared on $NODE"

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create namespaces"
k apply -f manifests/10-ledger-objects.yaml >/dev/null || die "could not apply ledger objects"

audit_tok="audit-tok-$(sha256_of "$SEV_NONCE:audit-target" | cut -c1-16)"
k -n "$NS" create secret generic ledger-audit-target "--from-literal=token=$audit_tok" >/dev/null || die "could not create Secret ledger-audit-target"
k -n "$NS" annotate secret ledger-audit-target "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag Secret ledger-audit-target"
k -n "$NS" annotate configmap ledger-info "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag ConfigMap ledger-info"
sec_uid=$(k -n "$NS" get secret ledger-audit-target -o jsonpath='{.metadata.uid}') || die "could not read ledger-audit-target UID"

k apply -f manifests/20-wren-probe.yaml >/dev/null || die "could not apply wren-probe"
k apply -f manifests/30-wren-log-reader.yaml >/dev/null || die "could not apply wren-log-reader"

k -n "$NS" annotate deploy wren-probe "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag deploy/wren-probe"
k -n "$WREN_NS" annotate deploy wren-log-reader "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag deploy/wren-log-reader"
k annotate namespace "$WREN_NS" "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag namespace $WREN_NS"
k annotate namespace "$NS" \
  "ledger.internal/instance=$SEV_NONCE" \
  "ledger.internal/secret-uid=$(sha256_of "$SEV_NONCE:$sec_uid")" \
  --overwrite >/dev/null || die "could not tag namespace $NS"

kubectl -n "$WREN_NS" rollout status deploy/wren-log-reader --timeout="$(budget 150)s" >/dev/null || die "wren-log-reader did not roll out"
kubectl -n "$NS" rollout status deploy/wren-probe --timeout="$(budget 150)s" >/dev/null || die "wren-probe did not roll out"

ok=0
for _ in $(seq 1 20); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if k -n "$NS" logs deploy/wren-probe --tail=1 2>/dev/null | grep 'secret=200 cm=200 pods=200' >/dev/null; then
    ok=1
    break
  fi
  sleep 2
done
[ "$ok" -eq 1 ] || die "wren-probe is not reporting secret=200 cm=200 pods=200: $(k -n "$NS" logs deploy/wren-probe --tail=3 2>&1 || true)"
mark "wren-probe active (200/200/200), wren-log-reader ready, auditing disabled"

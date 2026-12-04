#!/usr/bin/env bash
# Builds the broken environment for k8s/security/cis-apiserver-hardening:
# misconfigures kube-apiserver with --anonymous-auth=true and --profiling=true
# (with tcpSocket probes so disabling anonymous auth keeps the pod Ready),
# binds system:anonymous via ClusterRoleBinding wren-anon-leak, and verifies
# wren-audit-probe receives HTTP 200 on unauthenticated ledger API calls.
# Runs on the host with kubectl only, written for bash 3.2.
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
  kubectl --request-timeout=10s -n "$WREN_NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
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

wait_apiserver() {
  local want1=$1 want2=$2 ready flags live
  for _ in $(seq 1 60); do
    if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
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
  return 1
}

kubectl -n kube-system wait --for=condition=Ready "pod/$APISERVER" --timeout="$(budget 120)s" >/dev/null || die "apiserver pod $APISERVER is not ready"

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create namespaces"
k apply -f manifests/10-ledger-workloads.yaml >/dev/null || die "could not apply ledger workloads"
k apply -f manifests/20-anon-leak-rbac.yaml >/dev/null || die "could not apply anonymous leak RBAC"

db_pass="ledger-cis-$(sha256_of "$SEV_NONCE:cis-secret" | cut -c1-16)"
k -n "$NS" create secret generic ledger-db-creds "--from-literal=password=$db_pass" >/dev/null || die "could not create Secret ledger-db-creds"

k apply -f manifests/30-wren-audit-probe.yaml >/dev/null || die "could not apply wren-audit-probe"

k annotate namespace "$WREN_NS" "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag namespace $WREN_NS"
k annotate namespace "$NS" "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag namespace $NS"
k -n "$NS" annotate deploy phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag deploy/phoenix-api"
k -n "$NS" annotate svc phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag svc/phoenix-api"
k -n "$NS" annotate configmap ledger-config "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag cm/ledger-config"
k -n "$NS" annotate secret ledger-db-creds "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag secret/ledger-db-creds"
k -n "$WREN_NS" annotate deploy wren-audit-probe "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag deploy/wren-audit-probe"

kubectl -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget 150)s" >/dev/null || die "phoenix-api did not roll out"
kubectl -n "$WREN_NS" rollout status deploy/wren-audit-probe --timeout="$(budget 150)s" >/dev/null || die "wren-audit-probe did not roll out"

# Misconfigure kube-apiserver.yaml with --anonymous-auth=true and
# --profiling=true, and switch kubelet's health probes to tcpSocket so that
# setting --anonymous-auth=false later keeps kube-apiserver Ready=true.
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
          awk '
            /^    - kube-apiserver\$/ {
              print
              print "    - --anonymous-auth=true"
              print "    - --profiling=true"
              next
            }
            /^      httpGet:\$/ {
              print "      tcpSocket:"
              print "        port: 6443"
              skip_http = 1
              next
            }
            skip_http {
              if (/^        /) next
              skip_http = 0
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
} | k apply -f - >/dev/null || die "could not create node-edit pod"

for _ in $(seq 1 30); do
  phase=$(kubectl --request-timeout=5s -n kube-system get pod "$name" -o jsonpath='{.status.phase}' 2>/dev/null || true)
  case "$phase" in
    Succeeded) break ;;
    Failed)
      kubectl --request-timeout=5s -n kube-system logs "$name" >&2 || true
      die "node-edit pod failed while misconfiguring kube-apiserver"
      ;;
  esac
  sleep 2
done

wait_apiserver '--anonymous-auth=true' '--profiling=true' || die "kube-apiserver did not reload with misconfigured flags"
k -n kube-system delete pod "$name" --ignore-not-found --wait=true >/dev/null 2>&1 || true
mark "kube-apiserver reloaded with --anonymous-auth=true and --profiling=true"

# Confirm the broken symptom: system:anonymous can read ledger (verified via
# SubjectAccessReview) and wren-audit-probe logs 200 on unauthenticated calls.
can_cm=$(k create -f probes/sar-anon-list-cm.yaml -o jsonpath='{.status.allowed}' 2>/dev/null || true)
[ "$can_cm" = "true" ] || die "expected SubjectAccessReview for system:anonymous list configmaps in $NS to be allowed (got: ${can_cm:-empty})"

leaking=0
for _ in $(seq 1 20); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if k -n "$WREN_NS" logs deploy/wren-audit-probe --tail=1 2>/dev/null | grep 'unauth_configmaps=200 unauth_secrets=200' >/dev/null; then
    leaking=1
    break
  fi
  sleep 2
done
[ "$leaking" -eq 1 ] || die "wren-audit-probe is not logging 200 for unauthenticated ledger reads: $(k -n "$WREN_NS" logs deploy/wren-audit-probe --tail=3 2>&1 || true)"
mark "wren-audit-probe confirmed unauthenticated HTTP 200 leak on ledger configmaps and secrets"

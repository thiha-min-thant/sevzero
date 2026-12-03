#!/usr/bin/env bash
# Prepares the starting state for k8s/networking/preserve-client-ip:
# phoenix-api running on one of two workers behind a NodePort Service with the
# default Cluster externalTrafficPolicy, and wren-probe on the control plane's
# host network calling /clientip on both workers. Nothing is broken; the
# trainee switches externalTrafficPolicy in place. Runs on the host with
# kubectl only, written for bash 3.2.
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
  kubectl --request-timeout=10s -n "$NS" get all -o wide >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}
field_of() {
  local line=$1 key=$2 tok
  for tok in $line; do
    case "$tok" in
      "${key}="*) printf '%s\n' "${tok#*=}"; return 0 ;;
    esac
  done
  return 0
}

# kind waits for the control plane only; the workers join a little later.
kubectl wait --for=condition=Ready nodes --all --timeout="$(budget 180)s" >/dev/null \
  || die "not every node became Ready: $(k get nodes 2>&1 || true)"

WORKERS=$(k get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort) \
  || die "could not list the worker nodes"
[ "$(printf '%s\n' "$WORKERS" | grep -c .)" = "2" ] || die "expected two worker nodes, found: $WORKERS"
WORKER1=$(printf '%s\n' "$WORKERS" | sed -n '1p')
WORKER2=$(printf '%s\n' "$WORKERS" | sed -n '2p')

WORKER1_IP=$(k get node "$WORKER1" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}') || die "could not read $WORKER1 IP"
WORKER2_IP=$(k get node "$WORKER2" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}') || die "could not read $WORKER2 IP"
CP_IP=$(k get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}') \
  || die "could not read control plane IP"
WORKER1_IP=${WORKER1_IP%% *}
WORKER2_IP=${WORKER2_IP%% *}
CP_IP=${CP_IP%% *}
[ -n "$WORKER1_IP" ] && [ -n "$WORKER2_IP" ] && [ -n "$CP_IP" ] \
  || die "missing node InternalIP (cp=$CP_IP w1=$WORKER1_IP w2=$WORKER2_IP)"

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create the namespace"

# Place phoenix-api deterministically on WORKER1 without pinning its spec, so
# WORKER2 stays empty and schedulable once setup returns.
k cordon "$WORKER2" >/dev/null || die "could not cordon $WORKER2"
k apply -f manifests/10-phoenix-api.yaml >/dev/null || { k uncordon "$WORKER2" >/dev/null 2>&1 || true; die "could not apply phoenix-api"; }
k -n "$NS" annotate deploy phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || { k uncordon "$WORKER2" >/dev/null 2>&1 || true; die "could not tag deploy/phoenix-api"; }
k -n "$NS" annotate svc phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || { k uncordon "$WORKER2" >/dev/null 2>&1 || true; die "could not tag svc/phoenix-api"; }
kubectl -n "$NS" rollout status deploy/phoenix-api --timeout="$(budget 150)s" >/dev/null \
  || { k uncordon "$WORKER2" >/dev/null 2>&1 || true; die "phoenix-api did not roll out"; }
k uncordon "$WORKER2" >/dev/null || die "could not uncordon $WORKER2"

api_node=$(k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{.items[0].spec.nodeName}') || die "could not read phoenix-api node"
[ "$api_node" = "$WORKER1" ] || die "phoenix-api landed on '$api_node', expected '$WORKER1'"

# Create wren-probe after svc/phoenix-api so check.sh can detect a recreated
# Service even if the nonce annotation was copied.
sleep 1
sed \
  -e "s|__WORKER1_NAME__|$WORKER1|g" \
  -e "s|__WORKER1_IP__|$WORKER1_IP|g" \
  -e "s|__WORKER2_NAME__|$WORKER2|g" \
  -e "s|__WORKER2_IP__|$WORKER2_IP|g" \
  manifests/20-wren-probe.yaml | k apply -f - >/dev/null || die "could not apply wren-probe"
k -n "$NS" annotate deploy wren-probe "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag deploy/wren-probe"
kubectl -n "$NS" rollout status deploy/wren-probe --timeout="$(budget 120)s" >/dev/null \
  || die "wren-probe did not roll out"

generations=$(k -n "$NS" get deploy phoenix-api wren-probe -o jsonpath='{range .items[*]}{.metadata.generation}{end}') \
  || die "could not read Deployment generations"
[ "$generations" = "22" ] || die "Deployments' generations are '$generations' after tagging, not 2 and 2; check.sh relies on that"

# The starting state: both workers answer node port 30080, and on both workers
# phoenix-api sees a SNATted address rather than wren-probe's address.
seen=0
last=""
for _ in $(seq 1 30); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  last=$(k -n "$NS" logs deploy/wren-probe --tail=1 2>/dev/null || true)
  from_val=$(field_of "$last" from)
  w1_val=$(field_of "$last" "$WORKER1")
  w2_val=$(field_of "$last" "$WORKER2")
  if [ "$from_val" = "$CP_IP" ] \
    && [ -n "$w1_val" ] && [ "$w1_val" != "unreachable" ] && [ "$w1_val" != "$CP_IP" ] \
    && [ -n "$w2_val" ] && [ "$w2_val" != "unreachable" ] && [ "$w2_val" != "$CP_IP" ]; then
    seen=1
    break
  fi
  sleep 2
done
[ "$seen" -eq 1 ] || die "wren-probe did not observe SNATted answers from both workers (cp=$CP_IP, latest: ${last:-none})"
mark "phoenix-api runs on $WORKER1; both workers answer port 30080 with SNATted source addresses ($last)"

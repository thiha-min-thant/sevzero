#!/usr/bin/env bash
# Plants the incident for k8s/security/reduce-host-footprint: phoenix-agent
# running in namespace ledger with hostNetwork, hostPID, hostIPC, privileged,
# root user, a writable hostPath mount of /etc, and a mounted ServiceAccount
# token, while phoenix-web polls it on port 8080. Captures the node's root
# namespaces from the broken pod and seals baseline marks on the namespace.
# Runs on the host with kubectl only, written for bash 3.2.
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

mark_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$SEV_NONCE" "$1" | sha256sum)
  else
    digest=$(printf '%s:%s' "$SEV_NONCE" "$1" | shasum -a 256)
  fi
  printf '%s' "${digest:0:16}"
}

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/10-phoenix-agent.yaml >/dev/null || die "could not apply phoenix-agent"
k apply -f manifests/15-phoenix-agent-svc.yaml >/dev/null || die "could not apply phoenix-agent Service"
kubectl -n "$NS" rollout status deploy/phoenix-agent --timeout="$(budget 150)s" >/dev/null || die "phoenix-agent did not roll out"

k apply -f manifests/20-phoenix-web.yaml >/dev/null || die "could not apply phoenix-web"
kubectl -n "$NS" rollout status deploy/phoenix-web --timeout="$(budget 120)s" >/dev/null || die "phoenix-web did not roll out"

# Capture the host node's root net, pid and ipc namespace IDs directly from
# phoenix-agent while it still shares all three host namespaces.
node_ns=$(k -n "$NS" exec deploy/phoenix-agent -c agent -- sh -c 'readlink /proc/self/ns/net; readlink /proc/self/ns/pid; readlink /proc/self/ns/ipc') \
  || die "could not read node namespace IDs from phoenix-agent"
node_net=$(printf '%s\n' "$node_ns" | sed -n 1p)
node_pid=$(printf '%s\n' "$node_ns" | sed -n 2p)
node_ipc=$(printf '%s\n' "$node_ns" | sed -n 3p)
case "$node_net|$node_pid|$node_ipc" in
  net:\[*\]\|pid:\[*\]\|ipc:\[*\]) ;;
  *) die "unexpected node namespace IDs: $node_net | $node_pid | $node_ipc" ;;
esac

# Verify baseline HTTP connectivity from phoenix-web before finishing setup.
ok=0
for _ in $(seq 1 25); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if k -n "$NS" logs deploy/phoenix-web -c web --tail=3 2>/dev/null | grep ' ok ' >/dev/null; then
    ok=1
    break
  fi
  sleep 3
done
[ "$ok" -eq 1 ] || die "phoenix-web never received an ok response from phoenix-agent"

ns_uid=$(k get ns "$NS" -o jsonpath='{.metadata.uid}') || die "could not read namespace $NS uid"
agent_uid=$(k -n "$NS" get deploy phoenix-agent -o jsonpath='{.metadata.uid}') || die "could not read phoenix-agent uid"
svc_uid=$(k -n "$NS" get svc phoenix-agent -o jsonpath='{.metadata.uid}') || die "could not read phoenix-agent Service uid"
web_uid=$(k -n "$NS" get deploy phoenix-web -o jsonpath='{.metadata.uid}') || die "could not read phoenix-web uid"

ns_mark=$(mark_of "ns:$NS:$ns_uid")
agent_mark=$(mark_of "deploy:phoenix-agent:$agent_uid")
svc_mark=$(mark_of "svc:phoenix-agent:$svc_uid")
web_mark=$(mark_of "deploy:phoenix-web:$web_uid")
node_net_mark=$(mark_of "net:$node_net")
node_pid_mark=$(mark_of "pid:$node_pid")
node_ipc_mark=$(mark_of "ipc:$node_ipc")
seal=$(mark_of "seal:$agent_mark|$svc_mark|$web_mark|$node_net_mark|$node_pid_mark|$node_ipc_mark")

k -n "$NS" annotate deploy phoenix-agent "ledger.internal/instance=$agent_mark" --overwrite >/dev/null || die "could not tag phoenix-agent"
k -n "$NS" annotate svc phoenix-agent "ledger.internal/instance=$svc_mark" --overwrite >/dev/null || die "could not tag phoenix-agent Service"
k -n "$NS" annotate deploy phoenix-web "ledger.internal/instance=$web_mark" --overwrite >/dev/null || die "could not tag phoenix-web"
k annotate ns "$NS" \
  "ledger.internal/instance=$ns_mark" \
  "ledger.internal/agent-deploy=$agent_mark" \
  "ledger.internal/agent-svc=$svc_mark" \
  "ledger.internal/web-deploy=$web_mark" \
  "ledger.internal/node-net=$node_net_mark" \
  "ledger.internal/node-pid=$node_pid_mark" \
  "ledger.internal/node-ipc=$node_ipc_mark" \
  "ledger.internal/seal=$seal" \
  --overwrite >/dev/null || die "could not seal scenario marks on namespace $NS"

mark "phoenix-agent runs privileged on the host namespaces and answers phoenix-web"

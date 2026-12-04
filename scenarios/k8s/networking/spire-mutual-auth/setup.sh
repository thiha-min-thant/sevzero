#!/usr/bin/env bash
# Prepares the starting state for k8s/networking/spire-mutual-auth: a
# single-node kind cluster running Cilium with SPIRE mutual authentication
# enabled (spire-server and spire-agent in cilium-spire for trust domain
# spiffe.cilium), phoenix-api answering HTTP 200 to both phoenix-web and
# phoenix-probe, and no mutual-authentication policy applied yet. Host script:
# bash 3.2, kubectl only.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
SPIRE_NS=cilium-spire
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
  kubectl --request-timeout=10s -n "$SPIRE_NS" get all -o wide >&2 || true
  kubectl --request-timeout=10s -n "$SPIRE_NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 10 >&2 || true
  kubectl --request-timeout=10s -n "$NS" get all -o wide >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 10 >&2 || true
  exit 1
}
wait_log() {
  local deploy=$1 pattern=$2 tries=$3 i=0
  while [ "$i" -lt "$tries" ]; do
    if [ "$(date +%s)" -ge "$DEADLINE" ]; then return 1; fi
    if k -n "$NS" logs "deploy/$deploy" --tail=2 2>/dev/null | grep -E "$pattern" >/dev/null; then return 0; fi
    sleep 2
    i=$(( i + 1 ))
  done
  return 1
}
is_uint() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

ADDON="$SEV_SCENARIO_DIR/../../_addons/cilium"
[ -f "$ADDON/install.sh" ] || die "the Cilium add-on is not at $ADDON; this scenario needs scenarios/k8s/_addons beside its topic directory"
# shellcheck source=/dev/null
. "$ADDON/install.sh"

install_cilium "$ADDON"

# 1. Deploy SPIRE Server and register Cilium's agent and operator identities.
k apply -f manifests/05-spire-server.yaml >/dev/null || die "could not apply SPIRE server manifests"
kubectl -n "$SPIRE_NS" rollout status sts/spire-server --timeout="$(budget 120)s" >/dev/null \
  || die "StatefulSet spire-server did not become ready"

# Wait for k8sbundle notifier to populate spire-bundle before starting spire-agent.
bundle_ok=0
for _ in $(seq 1 30); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  bundle=$(k -n "$SPIRE_NS" get cm spire-bundle -o jsonpath='{.data.bundle\.crt}' 2>/dev/null || true)
  if [ -n "$bundle" ]; then
    bundle_ok=1
    break
  fi
  sleep 1
done
[ "$bundle_ok" -eq 1 ] || die "ConfigMap spire-bundle in $SPIRE_NS was not populated by spire-server"

srv_ok=0
for _ in $(seq 1 20); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if k -n "$SPIRE_NS" exec sts/spire-server -c spire-server -- \
      /opt/spire/bin/spire-server healthcheck -socketPath /tmp/spire-server/private/api.sock >/dev/null 2>&1; then
    srv_ok=1
    break
  fi
  sleep 1
done
[ "$srv_ok" -eq 1 ] || die "spire-server failed healthcheck"

k -n "$SPIRE_NS" exec sts/spire-server -c spire-server -- \
  /opt/spire/bin/spire-server entry create \
  -socketPath /tmp/spire-server/private/api.sock \
  -spiffeID spiffe://spiffe.cilium/ns/cilium-spire/sa/spire-agent \
  -selector k8s_psat:agent_ns:cilium-spire \
  -selector k8s_psat:agent_sa:spire-agent \
  -node >/dev/null || die "could not register spire-agent entry"

k -n "$SPIRE_NS" exec sts/spire-server -c spire-server -- \
  /opt/spire/bin/spire-server entry create \
  -socketPath /tmp/spire-server/private/api.sock \
  -spiffeID spiffe://spiffe.cilium/cilium-agent \
  -parentID spiffe://spiffe.cilium/ns/cilium-spire/sa/spire-agent \
  -selector k8s:ns:kube-system \
  -selector k8s:sa:cilium >/dev/null || die "could not register cilium-agent entry"

k -n "$SPIRE_NS" exec sts/spire-server -c spire-server -- \
  /opt/spire/bin/spire-server entry create \
  -socketPath /tmp/spire-server/private/api.sock \
  -spiffeID spiffe://spiffe.cilium/cilium-operator \
  -parentID spiffe://spiffe.cilium/ns/cilium-spire/sa/spire-agent \
  -selector k8s:ns:kube-system \
  -selector k8s:sa:cilium-operator >/dev/null || die "could not register cilium-operator entry"

# 2. Deploy SPIRE Agent after spire-server, spire-bundle, and entries are ready.
k apply -f manifests/06-spire-agent.yaml >/dev/null || die "could not apply SPIRE agent manifests"
kubectl -n "$SPIRE_NS" rollout status ds/spire-agent --timeout="$(budget 120)s" >/dev/null \
  || die "DaemonSet spire-agent did not become ready"

k annotate namespace "$SPIRE_NS" "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag namespace $SPIRE_NS"
k -n "$SPIRE_NS" annotate sts spire-server "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag StatefulSet spire-server"
k -n "$SPIRE_NS" annotate ds spire-agent "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag DaemonSet spire-agent"

mark "SPIRE server and agent ready in $SPIRE_NS"

# 3. Enable Cilium mutual authentication with SPIRE and mount the agent socket.
k -n kube-system patch cm cilium-config --type merge -p '{
  "data": {
    "mesh-auth-enabled": "true",
    "mesh-auth-mutual-enabled": "true",
    "mesh-auth-mutual-listener-port": "4250",
    "mesh-auth-spire-agent-socket": "/run/spire/sockets/agent/agent.sock",
    "mesh-auth-mutual-connect-timeout": "5s",
    "mesh-auth-spire-server-address": "spire-server.cilium-spire.svc:8081",
    "mesh-auth-spire-server-connection-timeout": "30s",
    "mesh-auth-spire-admin-socket": "/run/spire/sockets/admin.sock",
    "mesh-auth-spiffe-trust-domain": "spiffe.cilium"
  }
}' >/dev/null || cilium_die "could not patch cilium-config for SPIRE mutual authentication"

k -n kube-system patch ds cilium --type strategic -p '{
  "spec": {
    "template": {
      "spec": {
        "containers": [{
          "name": "cilium-agent",
          "volumeMounts": [{
            "name": "spire-agent-socket",
            "mountPath": "/run/spire/sockets",
            "readOnly": false
          }]
        }],
        "volumes": [{
          "name": "spire-agent-socket",
          "hostPath": {
            "path": "/run/spire/sockets",
            "type": "DirectoryOrCreate"
          }
        }]
      }
    }
  }
}' >/dev/null || cilium_die "could not patch DaemonSet cilium to mount SPIRE socket"

k -n kube-system patch deploy cilium-operator --type strategic -p '{
  "spec": {
    "template": {
      "spec": {
        "containers": [{
          "name": "cilium-operator",
          "volumeMounts": [{
            "name": "spire-agent-socket",
            "mountPath": "/run/spire/sockets/agent",
            "readOnly": true
          }]
        }],
        "volumes": [{
          "name": "spire-agent-socket",
          "hostPath": {
            "path": "/run/spire/sockets/agent",
            "type": "DirectoryOrCreate"
          }
        }]
      }
    }
  }
}' >/dev/null || cilium_die "could not patch Deployment cilium-operator to mount SPIRE socket"

kubectl -n kube-system rollout status ds/cilium --timeout="$(budget 120)s" >/dev/null \
  || cilium_die "DaemonSet cilium did not roll out with SPIRE mutual auth"
kubectl -n kube-system rollout status deploy/cilium-operator --timeout="$(budget 120)s" >/dev/null \
  || cilium_die "Deployment cilium-operator did not roll out with SPIRE mutual auth"

hubble_ok=0
for _ in $(seq 1 15); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if hubble observe --last 1 >/dev/null 2>&1; then
    hubble_ok=1
    break
  fi
  sleep 2
done
[ "$hubble_ok" -eq 1 ] || cilium_die "Hubble did not recover after enabling SPIRE mutual auth"
mark "Cilium rolled out with SPIRE mutual authentication enabled"

# 4. Deploy Ledger workloads and verify SPIFFE identities + baseline traffic.
k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/10-phoenix-api.yaml -f manifests/20-phoenix-web.yaml -f manifests/21-phoenix-probe.yaml >/dev/null \
  || die "could not apply Ledger workloads"

k annotate namespace "$NS" "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag namespace $NS"
# Single annotate on each Deployment bumps metadata.generation to 2.
k -n "$NS" annotate deploy phoenix-api phoenix-web phoenix-probe "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag the Deployments"
k -n "$NS" annotate svc phoenix-api "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null \
  || die "could not tag Service phoenix-api"

for d in phoenix-api phoenix-web phoenix-probe; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null \
    || die "$d did not roll out"
done

# Wait for cilium-operator to register SPIFFE identities for phoenix-api and phoenix-web.
identities_ok=0
api_id=""
web_id=""
for _ in $(seq 1 25); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  api_id=$(k -n "$NS" get ciliumendpoints -l app=phoenix-api -o jsonpath='{.items[0].status.identity.id}' 2>/dev/null || true)
  web_id=$(k -n "$NS" get ciliumendpoints -l app=phoenix-web -o jsonpath='{.items[0].status.identity.id}' 2>/dev/null || true)
  if is_uint "$api_id" && is_uint "$web_id"; then
    entries=$(k -n "$SPIRE_NS" exec sts/spire-server -c spire-server -- \
      /opt/spire/bin/spire-server entry show -socketPath /tmp/spire-server/private/api.sock 2>/dev/null || true)
    case "$entries" in
      *"spiffe://spiffe.cilium/identity/$api_id"*)
        case "$entries" in
          *"spiffe://spiffe.cilium/identity/$web_id"*)
            identities_ok=1
            break
            ;;
        esac
        ;;
    esac
  fi
  sleep 2
done
[ "$identities_ok" -eq 1 ] || cilium_die "SPIRE server did not register SPIFFE identities for phoenix-api (${api_id:-none}) and phoenix-web (${web_id:-none})"

wait_log phoenix-web ' api=200$' 20 || cilium_die "phoenix-web is not receiving HTTP 200 from phoenix-api at start"
wait_log phoenix-probe ' api=200$' 20 || cilium_die "phoenix-probe is not receiving HTTP 200 from phoenix-api at start"

auth_list=$(k -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf auth list 2>/dev/null || true)
case "$auth_list" in
  *spire*) cilium_die "expected no active SPIRE auth entries at start, got: $auth_list" ;;
esac

mark "workloads ready (phoenix-api ID=$api_id, phoenix-web ID=$web_id); SPIRE identities issued, both callers get 200 with no mutual-auth policy yet"

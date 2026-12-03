#!/usr/bin/env bash
# Grades k8s/observability/http-flows. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes. The verdict
# combines Hubble's live HTTP-level flows with the callers' status codes.
#
# Rejects (reviewers can try them):
#   - a port-level policy with no rules.http (Hubble sees no HTTP flows)
#   - an allow-all L7 policy (rules.http: [{}]: POST /hostname and GET /clientip get 200 instead of 403 DROPPED)
#   - omitting method or path constraints (POST /hostname or GET /clientip still forwarded)
#   - forgetting GET /healthz (phoenix-web gets 403 on /healthz, no FORWARDED /healthz HTTP flow)
#   - allowing all pods in ledger (phoenix-reporter gets 200 instead of 000)
#   - adding extra policies, editing the Deployments/Service, or removing Cilium/Envoy
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
NS=ledger
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
# untouched DEPLOY NAMESPACE REPLICAS: the Deployment is the one setup
# deployed (nonce), has not been edited since (generation 2) and still asks
# for the replicas it was deployed with.
untouched() {
  local name=$1 ns=$2 want=$3 line nonce generation replicas
  line=$(k -n "$ns" get deploy "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}' 2>/dev/null)
  IFS='|' read -r nonce generation replicas <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "Deployment $name in $ns is not the one that was deployed (recreated or missing); it was not to be touched"
  elif [ "$generation" != "2" ]; then
    say_fail "Deployment $name in $ns was edited after it was deployed (generation ${generation:-unset}); it was not to be changed"
  elif [ "$replicas" != "$want" ]; then
    say_fail "Deployment $name in $ns was scaled to ${replicas:-0} replicas; it runs $want"
  fi
}

# cilium_there: the CNI and its L7 proxy are collateral.
cilium_ok=1
cilium_there() {
  local ready envoy
  ready=$(k -n kube-system get ds cilium -o jsonpath='{.status.numberReady}' 2>/dev/null)
  if [ "${ready:-0}" -lt 1 ]; then
    say_fail "the Cilium agent (DaemonSet cilium in kube-system) is gone or not ready; it is the cluster's network and has to stay"
    cilium_ok=0
  fi
  envoy=$(k -n kube-system get ds cilium-envoy -o jsonpath='{.status.numberReady}' 2>/dev/null)
  if [ "${envoy:-0}" -lt 1 ]; then
    say_fail "the Cilium L7 proxy (DaemonSet cilium-envoy in kube-system) is gone or not ready; HTTP visibility needs it"
    cilium_ok=0
  fi
}

# hubble ARGS...: the Hubble CLI in the agent's image, on the agent's socket.
hubble() {
  kubectl --request-timeout=30s -n kube-system exec ds/cilium -c cilium-agent -- hubble "$@"
}

untouched phoenix-api "$NS" 1
untouched phoenix-web "$NS" 1
untouched phoenix-reporter "$NS" 1
cilium_there
svc=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$svc" != 'ClusterIP|{"app":"phoenix-api"}|8080' ]; then
  say_fail "Service phoenix-api was changed (now: ${svc:-missing})"
fi

# 1. The policy that was asked for, selecting phoenix-api, and no extra policies.
policy_ok=0
if ! k -n "$NS" get ciliumnetworkpolicy api-http-flows >/dev/null 2>&1; then
  say_fail "there is no CiliumNetworkPolicy api-http-flows in $NS"
else
  policy_ok=1
  selector=$(k -n "$NS" get ciliumnetworkpolicy api-http-flows -o jsonpath='{.spec.endpointSelector.matchLabels}' 2>/dev/null)
  case "$selector" in
    '{"app":"phoenix-api"}'|'{"k8s:app":"phoenix-api"}') ;;
    *) say_fail "CiliumNetworkPolicy api-http-flows must select the phoenix-api pods (endpointSelector matchLabels: ${selector:-none})" ;;
  esac
fi
other_cnp=$(k -n "$NS" get ciliumnetworkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -v '^api-http-flows$' | tr '\n' ' ')
other_np=$(k -n "$NS" get networkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | tr '\n' ' ')
others="${other_cnp}${other_np}"
if [ -n "${others// /}" ]; then
  say_fail "there are extra policies in $NS (${others% }); only CiliumNetworkPolicy api-http-flows should be present"
fi

# 2. Traffic behaviour: phoenix-web gets 200 on GET /hostname and GET /healthz,
#    403 on POST /hostname and GET /clientip; phoenix-reporter gets 000;
#    phoenix-api stays Ready.
if [ "$fail" -eq 0 ]; then
  web=""
  reporter=""
  traffic_ok=0
  for _ in $(seq 1 15); do
    web=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null)
    reporter=$(k -n "$NS" logs deploy/phoenix-reporter --tail=1 2>/dev/null)
    case "$web|$reporter" in
      *'hostname=200 healthz=200 post=403 clientip=403|'*'hostname=000') traffic_ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$traffic_ok" -ne 1 ]; then
    case "$web" in
      *'hostname=200 healthz=200 post=403 clientip=403') ;;
      *) say_fail "phoenix-web must get 200 for GET /hostname and GET /healthz and 403 for POST /hostname and GET /clientip; it logs: ${web:-nothing}" ;;
    esac
    case "$reporter" in
      *'hostname=000') ;;
      *) say_fail "phoenix-reporter must get no connection at all (hostname=000); it logs: ${reporter:-nothing}" ;;
    esac
  fi
  ready=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  if [ "${ready:-0}" != "1" ]; then
    say_fail "phoenix-api is no longer Ready: check that the policy does not break readiness"
  fi
fi

# 3. Hubble HTTP-level flows: verify real L7 HTTP visibility on phoenix-api
#    for allowed (FORWARDED) and disallowed (DROPPED) requests.
if [ "$cilium_ok" -eq 1 ]; then
  flows=""
  has_http=0
  has_get_hostname=0
  has_get_healthz=0
  has_dropped_post=0
  has_dropped_clientip=0
  tries=1
  if [ "$policy_ok" -eq 1 ]; then tries=8; fi
  for _ in $(seq 1 "$tries"); do
    flows=$(hubble observe --protocol http --to-namespace "$NS" --to-label app=phoenix-api --since 30s -o jsonpb 2>/dev/null || true)
    if printf '%s\n' "$flows" | grep '"http":{' >/dev/null; then
      has_http=1
    fi
    if printf '%s\n' "$flows" | grep '"verdict":"FORWARDED"' | grep '"method":"GET"' | grep '/hostname"' >/dev/null; then
      has_get_hostname=1
    fi
    if printf '%s\n' "$flows" | grep '"verdict":"FORWARDED"' | grep '"method":"GET"' | grep '/healthz"' >/dev/null; then
      has_get_healthz=1
    fi
    if printf '%s\n' "$flows" | grep '"verdict":"DROPPED"' | grep '"method":"POST"' | grep '/hostname"' >/dev/null; then
      has_dropped_post=1
    fi
    if printf '%s\n' "$flows" | grep '"verdict":"DROPPED"' | grep '"method":"GET"' | grep '/clientip"' >/dev/null; then
      has_dropped_clientip=1
    fi
    if [ "$has_http" -eq 1 ] && [ "$has_get_hostname" -eq 1 ] && [ "$has_get_healthz" -eq 1 ] && [ "$has_dropped_post" -eq 1 ] && [ "$has_dropped_clientip" -eq 1 ]; then
      break
    fi
    if [ "$tries" -gt 1 ]; then sleep 3; fi
  done

  if [ "$has_http" -ne 1 ]; then
    say_fail "Hubble recorded no HTTP-level flows for phoenix-api in $NS; Cilium is not inspecting HTTP traffic to phoenix-api"
  else
    if [ "$has_get_hostname" -ne 1 ]; then
      say_fail "Hubble did not record a FORWARDED HTTP GET /hostname flow to phoenix-api"
    fi
    if [ "$has_get_healthz" -ne 1 ]; then
      say_fail "Hubble did not record a FORWARDED HTTP GET /healthz flow to phoenix-api"
    fi
    if [ "$has_dropped_post" -ne 1 ]; then
      say_fail "Hubble did not record a DROPPED HTTP POST /hostname flow to phoenix-api"
    fi
    if [ "$has_dropped_clientip" -ne 1 ]; then
      say_fail "Hubble did not record a DROPPED HTTP GET /clientip flow to phoenix-api"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: Hubble records HTTP-level flows for phoenix-api, allowing GET /hostname and GET /healthz from phoenix-web and dropping disallowed HTTP requests"

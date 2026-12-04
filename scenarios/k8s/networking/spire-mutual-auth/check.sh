#!/usr/bin/env bash
# Grades k8s/networking/spire-mutual-auth. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - a plain CiliumNetworkPolicy without authentication.mode: required (even
#     when phoenix-web gets 200 and phoenix-probe gets 000)
#   - allowing phoenix-probe or using broad fromEndpoints/fromEntities/fromCIDR
#   - using wildcard endpointSelector: {} instead of selecting app=phoenix-api
#   - omitting toPorts (allowing all ports instead of TCP 8080)
#   - deleting or scaling down spire-server, spire-agent, Cilium, or workloads
#   - editing/scaling Deployments or Service phoenix-api
#   - priming the BPF auth cache with mode: required and then removing auth
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
NS=ledger
SPIRE_NS=cilium-spire
POLICY=api-spire-auth
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
is_uint() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}
# untouched DEPLOY NAMESPACE REPLICAS: nonce, generation 2, expected replicas
# and availableReplicas.
untouched() {
  local name=$1 ns=$2 want=$3 line nonce generation replicas avail
  line=$(k -n "$ns" get deploy "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}{"|"}{.status.availableReplicas}' 2>/dev/null)
  IFS='|' read -r nonce generation replicas avail <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "Deployment $name in $ns is not the one that was deployed (recreated or missing); it was not to be touched"
  elif [ "$generation" != "2" ]; then
    say_fail "Deployment $name in $ns was edited after it was deployed (generation ${generation:-unset}); it was not to be changed"
  elif [ "$replicas" != "$want" ]; then
    say_fail "Deployment $name in $ns was scaled to ${replicas:-0} replicas; it runs $want"
  elif [ "${avail:-0}" != "$want" ]; then
    if [ "$name" = "phoenix-api" ]; then
      say_fail "Deployment $name in $ns has ${avail:-0} available replicas (expected $want); ensure the policy does not block kubelet readiness probes"
    else
      say_fail "Deployment $name in $ns has ${avail:-0} available replicas (expected $want)"
    fi
  fi
}
# live_pod NS APP: sets LIVE_POD to the single non-terminating Running pod
# owned by a ReplicaSet of APP, or records a failure and clears LIVE_POD.
LIVE_POD=""
live_pod() {
  local ns=$1 app=$2 lines del name phase owner found=0 chosen="" bad=""
  LIVE_POD=""
  lines=$(k -n "$ns" get pods -l "app=$app" -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"|"}{.status.phase}{"|"}{.metadata.ownerReferences[?(@.controller==true)].kind}/{.metadata.ownerReferences[?(@.controller==true)].name}{"\n"}{end}' 2>/dev/null || true)
  while IFS='|' read -r del name phase owner; do
    [ -n "$del" ] && continue
    [ -n "$name" ] || continue
    found=$(( found + 1 ))
    case "$phase|$owner" in
      "Running|ReplicaSet/${app}-"*) chosen=$name ;;
      *) bad="$bad ${name}(${phase:-?},${owner:-unowned})" ;;
    esac
  done <<EOT
$lines
EOT
  if [ "$found" -ne 1 ] || [ -z "$chosen" ] || [ -n "$bad" ]; then
    say_fail "expected exactly 1 Running ReplicaSet-owned pod for app=$app in $ns (found $found${bad:+; unexpected:$bad})"
    return 1
  fi
  LIVE_POD=$chosen
}
# last_two_match NS DEPLOY CODE: true when the last two log lines both end in " api=CODE".
last_two_match() {
  local ns=$1 deploy=$2 want=$3 lines line n=0
  lines=$(k -n "$ns" logs "deploy/$deploy" --tail=2 2>/dev/null || true)
  while IFS= read -r line; do
    case "$line" in
      *" api=${want}") n=$(( n + 1 )) ;;
    esac
  done <<EOT
$lines
EOT
  [ "$n" -eq 2 ]
}

# 1. Collateral: namespaces, workloads, live pods, Service phoenix-api.
ns_nonce=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
if [ "$ns_nonce" != "$SEV_NONCE" ]; then
  echo "FAIL: namespace $NS is not the one that was deployed (recreated or missing); start the scenario again"
  exit 1
fi

untouched phoenix-api "$NS" 1
untouched phoenix-web "$NS" 1
untouched phoenix-probe "$NS" 1

if live_pod "$NS" phoenix-api; then api_pod=$LIVE_POD; else api_pod=""; fi
if live_pod "$NS" phoenix-web; then web_pod=$LIVE_POD; else web_pod=""; fi
if live_pod "$NS" phoenix-probe; then probe_pod=$LIVE_POD; else probe_pod=""; fi

svc=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}/{.spec.ports[*].targetPort}' 2>/dev/null)
if [ "$svc" != "$SEV_NONCE"'|ClusterIP|{"app":"phoenix-api"}|8080/8080' ]; then
  say_fail "Service phoenix-api in $NS was changed or recreated (now: ${svc:-missing}); it was not to be touched"
fi

# 2. Collateral: Cilium and SPIRE infrastructure.
cilium_healthy=1
ds_line=$(k -n kube-system get ds cilium -o jsonpath='{.status.numberReady}{"|"}{.status.updatedNumberScheduled}{"|"}{.status.desiredNumberScheduled}' 2>/dev/null)
IFS='|' read -r cilium_ready cilium_updated cilium_desired <<EOT
$ds_line
EOT
op_avail=$(k -n kube-system get deploy cilium-operator -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
if ! is_uint "${cilium_ready:-}" || ! is_uint "${cilium_desired:-}" \
   || [ "${cilium_ready:-0}" -lt 1 ] \
   || [ "${cilium_ready:-0}" != "${cilium_desired:-0}" ] \
   || [ "${cilium_updated:-0}" != "${cilium_desired:-0}" ]; then
  say_fail "DaemonSet cilium in kube-system is gone or not ready (ready=${cilium_ready:-0}, updated=${cilium_updated:-0}, desired=${cilium_desired:-0}); it must stay healthy"
  cilium_healthy=0
fi
if ! is_uint "${op_avail:-}" || [ "${op_avail:-0}" -lt 1 ]; then
  say_fail "Deployment cilium-operator in kube-system has ${op_avail:-0} available replicas; it must stay running"
  cilium_healthy=0
fi

cfg=$(k -n kube-system get cm cilium-config -o jsonpath='{.data.mesh-auth-enabled}{"|"}{.data.mesh-auth-mutual-enabled}{"|"}{.data.mesh-auth-mutual-listener-port}{"|"}{.data.mesh-auth-spire-server-address}{"|"}{.data.mesh-auth-spiffe-trust-domain}{"|"}{.data.enable-hubble}' 2>/dev/null)
if [ "$cfg" != "true|true|4250|spire-server.cilium-spire.svc:8081|spiffe.cilium|true" ]; then
  say_fail "ConfigMap cilium-config in kube-system altered mutual-auth or Hubble settings (now: ${cfg:-missing}); keep Cilium configuration intact"
fi

spire_healthy=1
spire_ns_nonce=$(k get namespace "$SPIRE_NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
if [ "$spire_ns_nonce" != "$SEV_NONCE" ]; then
  say_fail "namespace $SPIRE_NS is missing or was recreated; SPIRE must stay untouched"
  spire_healthy=0
fi

sts_line=$(k -n "$SPIRE_NS" get sts spire-server -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}{"|"}{.status.readyReplicas}' 2>/dev/null)
IFS='|' read -r sts_nonce sts_gen sts_rep sts_ready <<EOT
$sts_line
EOT
if [ "$sts_nonce" != "$SEV_NONCE" ] || [ "$sts_gen" != "1" ] || [ "$sts_rep" != "1" ] || [ "${sts_ready:-0}" != "1" ]; then
  say_fail "StatefulSet spire-server in $SPIRE_NS is missing, edited, or not ready (gen=${sts_gen:-?}, replicas=${sts_rep:-0}, ready=${sts_ready:-0}); SPIRE must stay running untouched"
  spire_healthy=0
fi

agent_line=$(k -n "$SPIRE_NS" get ds spire-agent -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.status.numberReady}{"|"}{.status.desiredNumberScheduled}' 2>/dev/null)
IFS='|' read -r ag_nonce ag_gen ag_ready ag_desired <<EOT
$agent_line
EOT
if [ "$ag_nonce" != "$SEV_NONCE" ] || [ "$ag_gen" != "1" ] \
   || ! is_uint "${ag_ready:-}" || ! is_uint "${ag_desired:-}" \
   || [ "${ag_ready:-0}" -lt 1 ] || [ "${ag_ready:-0}" != "${ag_desired:-0}" ]; then
  say_fail "DaemonSet spire-agent in $SPIRE_NS is missing, edited, or not ready (gen=${ag_gen:-?}, ready=${ag_ready:-0}, desired=${ag_desired:-0}); SPIRE must stay running untouched"
  spire_healthy=0
fi

if [ "$spire_healthy" -eq 1 ]; then
  if ! k -n "$SPIRE_NS" exec sts/spire-server -c spire-server -- \
      /opt/spire/bin/spire-server healthcheck -socketPath /tmp/spire-server/private/api.sock >/dev/null 2>&1; then
    say_fail "spire-server in $SPIRE_NS failed its live healthcheck"
    spire_healthy=0
  fi
  if ! k -n "$SPIRE_NS" exec ds/spire-agent -c spire-agent -- \
      /opt/spire/bin/spire-agent healthcheck -socketPath /run/spire/sockets/agent/agent.sock >/dev/null 2>&1; then
    say_fail "spire-agent in $SPIRE_NS failed its live healthcheck"
    spire_healthy=0
  fi
fi

# 3. Policy spec: CiliumNetworkPolicy api-spire-auth in ledger.
policy_ok=1
if ! k -n "$NS" get ciliumnetworkpolicy "$POLICY" >/dev/null 2>&1; then
  say_fail "CiliumNetworkPolicy $POLICY does not exist in namespace $NS"
  policy_ok=0
else
  ep_sel=$(k -n "$NS" get ciliumnetworkpolicy "$POLICY" -o jsonpath='{.spec.endpointSelector}' 2>/dev/null)
  case "$ep_sel" in
    ""|"{}"|'{"matchLabels":{}}')
      say_fail "CiliumNetworkPolicy $POLICY in $NS uses a wildcard endpointSelector (${ep_sel:-empty}); select only app=phoenix-api"
      policy_ok=0
      ;;
    *'"NotIn"'*|*'"DoesNotExist"'*|*'"Exists"'*)
      say_fail "CiliumNetworkPolicy $POLICY in $NS uses an overly broad endpointSelector ($ep_sel); select only app=phoenix-api"
      policy_ok=0
      ;;
    *'"phoenix-api"'*) ;;
    *)
      say_fail "CiliumNetworkPolicy $POLICY in $NS must select app=phoenix-api (endpointSelector: ${ep_sel:-none})"
      policy_ok=0
      ;;
  esac

  ingress_lines=$(k -n "$NS" get ciliumnetworkpolicy "$POLICY" -o jsonpath='{range .spec.ingress[*]}{.authentication.mode}{"|"}{.fromEndpoints}{"|"}{.fromEntities}{"|"}{.fromCIDR}{"|"}{.fromCIDRSet}{"|"}{.toPorts}{"\n"}{end}' 2>/dev/null || true)
  ingress_count=0
  bad_auth=0
  seen_modes=""
  broad_source=0
  has_web_source=0
  bad_ports=0
  while IFS='|' read -r auth_mode from_ep from_ent from_cidr from_cidr_set to_ports; do
    [ -z "$auth_mode$from_ep$from_ent$from_cidr$from_cidr_set$to_ports" ] && continue
    ingress_count=$(( ingress_count + 1 ))
    seen_modes="${seen_modes:+$seen_modes,}${auth_mode:-unset}"
    if [ "$auth_mode" != "required" ]; then
      bad_auth=1
    fi
    if [ -n "$from_ent" ] || [ -n "$from_cidr" ] || [ -n "$from_cidr_set" ]; then
      broad_source=1
    fi
    case "$from_ep" in
      ""|"[]"|"*"|*'{}'*|*'"NotIn"'*|*'"DoesNotExist"'*|*'"Exists"'*|*'"phoenix-probe"'*)
        broad_source=1
        ;;
      *'"phoenix-web"'*)
        has_web_source=1
        ;;
      *)
        broad_source=1
        ;;
    esac
    case "$to_ports" in
      *'"port":"8080"'*|*'"port":"http"'*) ;;
      *) bad_ports=1 ;;
    esac
  done <<EOT
$ingress_lines
EOT

  if [ "$ingress_count" -eq 0 ]; then
    say_fail "CiliumNetworkPolicy $POLICY in $NS defines no ingress rules"
    policy_ok=0
  else
    if [ "$bad_auth" -ne 0 ]; then
      say_fail "CiliumNetworkPolicy $POLICY in $NS must require SPIRE mutual authentication on every ingress rule (authentication.mode must be \"required\", found: ${seen_modes:-unset})"
      policy_ok=0
    fi
    if [ "$broad_source" -ne 0 ] || [ "$has_web_source" -ne 1 ]; then
      say_fail "CiliumNetworkPolicy $POLICY in $NS must allow ingress only from app=phoenix-web pods (no wildcard fromEndpoints, fromEntities, fromCIDR, or phoenix-probe)"
      policy_ok=0
    fi
    if [ "$bad_ports" -ne 0 ]; then
      say_fail "CiliumNetworkPolicy $POLICY in $NS must restrict ingress to TCP port 8080 via toPorts"
      policy_ok=0
    fi
  fi
fi

# 4. SPIRE workload identities + Cilium BPF datapath + live caller verdict.
api_ep=""
api_id=""
web_id=""
probe_id=""
if [ -n "$api_pod" ] && [ -n "$web_pod" ] && [ -n "$probe_pod" ]; then
  api_cep=$(k -n "$NS" get ciliumendpoints "$api_pod" -o jsonpath='{.status.id}{"|"}{.status.identity.id}' 2>/dev/null)
  IFS='|' read -r api_ep api_id <<EOT
$api_cep
EOT
  web_id=$(k -n "$NS" get ciliumendpoints "$web_pod" -o jsonpath='{.status.identity.id}' 2>/dev/null)
  probe_id=$(k -n "$NS" get ciliumendpoints "$probe_pod" -o jsonpath='{.status.identity.id}' 2>/dev/null)
fi

cep_ok=1
if ! is_uint "$api_ep" || ! is_uint "$api_id" || ! is_uint "$web_id" || ! is_uint "$probe_id"; then
  say_fail "could not read CiliumEndpoint IDs and identities for phoenix-api, phoenix-web, and phoenix-probe in $NS"
  cep_ok=0
fi

if [ "$spire_healthy" -eq 1 ] && [ "$cep_ok" -eq 1 ]; then
  spire_entries=$(k -n "$SPIRE_NS" exec sts/spire-server -c spire-server -- \
    /opt/spire/bin/spire-server entry show -socketPath /tmp/spire-server/private/api.sock 2>/dev/null || true)
  case "$spire_entries" in
    *"spiffe://spiffe.cilium/identity/$api_id"*) ;;
    *) say_fail "SPIRE server has no registered SPIFFE identity for phoenix-api (spiffe://spiffe.cilium/identity/$api_id)" ;;
  esac
  case "$spire_entries" in
    *"spiffe://spiffe.cilium/identity/$web_id"*) ;;
    *) say_fail "SPIRE server has no registered SPIFFE identity for phoenix-web (spiffe://spiffe.cilium/identity/$web_id)" ;;
  esac
fi

if [ "$cilium_healthy" -eq 1 ] && [ "$cep_ok" -eq 1 ]; then
  max_tries=1
  if [ "$policy_ok" -eq 1 ] && [ "$spire_healthy" -eq 1 ]; then
    max_tries=15
  fi

  web_ok=0
  probe_ok=0
  bpf_pol_ok=0
  bpf_pol_bad=""
  bpf_auth_ok=0

  i=0
  while [ "$i" -lt "$max_tries" ]; do
    web_ok=0
    probe_ok=0
    bpf_pol_ok=0
    bpf_pol_bad=""
    bpf_auth_ok=0

    if last_two_match "$NS" phoenix-web 200; then web_ok=1; fi
    if last_two_match "$NS" phoenix-probe 000; then probe_ok=1; fi

    pol_out=$(k -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf policy get "$api_ep" 2>/dev/null || true)
    pol_res=$(printf '%s\n' "$pol_out" | awk '
      function check_entry() {
        if (pol == "Allow" && dir == "Ingress") {
          if (labels ~ /(^| )reserved:host( |$)/ && labels !~ /k8s:app=/) {
            return
          }
          if (labels ~ /(^| )k8s:app=phoenix-web( |$)/ && labels ~ /(^| )k8s:io\.kubernetes\.pod\.namespace=ledger( |$)/ && port == "8080/TCP" && auth == "spire") {
            web_spire = 1
          } else {
            bad = bad (bad ? "; " : "") labels " (" port ", auth=" auth ")"
          }
        }
      }
      /^(Allow|Deny)[[:space:]]+/ {
        check_entry()
        pol = $1; dir = $2; labels = $3; port = $4; auth = $6
        next
      }
      /^[[:space:]]+[^[:space:]]/ {
        if (pol != "") {
          labels = labels " " $1
        }
        next
      }
      END {
        check_entry()
        printf "%d|%s\n", web_spire + 0, bad
      }
    ')
    IFS='|' read -r web_spire bpf_pol_bad <<EOT
$pol_res
EOT
    if [ "$web_spire" = "1" ] && [ -z "$bpf_pol_bad" ]; then
      bpf_pol_ok=1
    fi

    auth_out=$(k -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf auth list 2>/dev/null || true)
    auth_hit=$(printf '%s\n' "$auth_out" | awk -v api="$api_id" -v web="$web_id" '
      $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $4 == "spire" && (($1 == api && $2 == web) || ($1 == web && $2 == api)) { found = 1 }
      END { print found + 0 }
    ')
    if [ "$auth_hit" = "1" ]; then
      bpf_auth_ok=1
    fi

    if [ "$web_ok" -eq 1 ] && [ "$probe_ok" -eq 1 ] && [ "$bpf_pol_ok" -eq 1 ] && [ "$bpf_auth_ok" -eq 1 ]; then
      break
    fi
    i=$(( i + 1 ))
    if [ "$i" -lt "$max_tries" ]; then
      sleep 2
    fi
  done

  if [ "$web_ok" -ne 1 ]; then
    last_web=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null || true)
    say_fail "phoenix-web must receive HTTP 200 from phoenix-api (latest log: ${last_web:-none})"
  fi
  if [ "$probe_ok" -ne 1 ]; then
    last_probe=$(k -n "$NS" logs deploy/phoenix-probe --tail=1 2>/dev/null || true)
    say_fail "phoenix-probe must be denied with api=000 (latest log: ${last_probe:-none})"
  fi
  if [ "$bpf_pol_ok" -ne 1 ]; then
    if [ -n "$bpf_pol_bad" ]; then
      say_fail "Cilium BPF ingress policy on phoenix-api (endpoint $api_ep) allows unexpected or unauthenticated ingress: $bpf_pol_bad (only app=phoenix-web on 8080/TCP with auth=spire is permitted)"
    else
      say_fail "Cilium BPF ingress policy on phoenix-api (endpoint $api_ep) does not enforce auth=spire on 8080/TCP for app=phoenix-web"
    fi
  fi
  if [ "$bpf_auth_ok" -ne 1 ]; then
    say_fail "cilium-dbg bpf auth list has no active spire mutual-authentication entry between phoenix-api (identity $api_id) and phoenix-web (identity $web_id)"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: CiliumNetworkPolicy $POLICY enforces SPIRE mutual authentication (auth=spire) on TCP 8080 from phoenix-web (ID $web_id) to phoenix-api (ID $api_id), phoenix-probe is blocked (000), and all collateral is intact"

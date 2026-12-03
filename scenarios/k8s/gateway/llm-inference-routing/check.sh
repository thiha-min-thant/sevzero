#!/usr/bin/env bash
# Grades k8s/gateway/llm-inference-routing. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - bypassing InferencePool by creating a regular Service for phoenix-llm-large
#     and routing HTTPRoute to kind: Service
#   - omitting failureMode: FailOpen on InferencePool phoenix-llm-large
#     (defaults to FailClose, returning HTTP 500)
#   - attaching RateLimitPolicy to Gateway phoenix-edge or HTTPRoute
#     phoenix-llm-fast instead of HTTPRoute phoenix-llm-large
#   - leaving dryRun: true, wrong rejectCode (e.g. 503), or a rate that never
#     throttles bursts on phoenix-llm-large
#   - matching any X-Model-Tier header value (other hits phoenix-llm-large)
#   - editing Gateway phoenix-edge, InferencePool/HTTPRoute phoenix-llm-fast,
#     the Deployments, Endpoint Picker Services, CRD or controller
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

cr_untouched() {
  local kind=$1 name=$2 ns=$3 line nonce generation
  if [ -n "$ns" ]; then
    line=$(k -n "$ns" get "$kind" "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}' 2>/dev/null)
  else
    line=$(k get "$kind" "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}' 2>/dev/null)
  fi
  IFS='|' read -r nonce generation <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "$kind $name is not the one that was deployed (recreated or missing); it was not to be touched"
  elif [ "$generation" != "1" ]; then
    say_fail "$kind $name was edited (generation ${generation:-unset}); it was not to be changed"
  fi
}

controller_there() {
  local ready class args
  ready=$(k -n nginx-gateway get deploy nginx-gateway -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  args=$(k -n nginx-gateway get deploy nginx-gateway -o jsonpath='{.spec.template.spec.containers[0].args[*]}' 2>/dev/null)
  class=$(k get gatewayclass nginx -o jsonpath='{.spec.controllerName}' 2>/dev/null)
  if [ "${ready:-0}" -lt 1 ] || [ "$class" != "gateway.nginx.org/nginx-gateway-controller" ]; then
    say_fail "the Gateway API controller (Deployment nginx-gateway in nginx-gateway, GatewayClass nginx) is gone or not running"
  else
    case " $args " in
      *" --gateway-api-inference-extension "*) ;;
      *) say_fail "Deployment nginx-gateway no longer runs with --gateway-api-inference-extension" ;;
    esac
  fi
}

# 1. Collateral: Deployments, baseline Gateway/InferencePool/HTTPRoute,
#    Endpoint Picker Services, CRD, and controller.
untouched phoenix-llm-fast "$NS" 2
untouched phoenix-llm-large "$NS" 1
untouched phoenix-web "$NS" 1
controller_there
cr_untouched crd inferencepools.inference.networking.k8s.io ""
cr_untouched gateway phoenix-edge "$NS"
cr_untouched inferencepools phoenix-llm-fast "$NS"
cr_untouched httproutes phoenix-llm-fast "$NS"

gw_prog=$(k -n "$NS" get gateway phoenix-edge -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null)
if [ "$gw_prog" != "True" ]; then
  say_fail "Gateway phoenix-edge is not Programmed (now: ${gw_prog:-unset})"
fi

for s in phoenix-epp-fast phoenix-epp-large; do
  svc=$(k -n "$NS" get svc "$s" -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
  if [ "$svc" != "ClusterIP|{\"app\":\"$s\"}|9002" ]; then
    say_fail "Endpoint Picker Service $s was changed (now: ${svc:-missing}); leave it as deployed"
  fi
done

# Reject hand-created regular Services for the model servers. NGINX Gateway
# Fabric itself creates phoenix-edge-nginx and <pool>-pool-svc headless Services.
extra_svcs=""
for s in $(k -n "$NS" get services -o jsonpath='{range .items[*]}{.metadata.name} {end}' 2>/dev/null); do
  case "$s" in
    phoenix-edge-nginx|phoenix-epp-fast|phoenix-epp-large|phoenix-llm-fast-pool-svc|phoenix-llm-large-pool-svc) ;;
    *) extra_svcs="$extra_svcs$s " ;;
  esac
done
if [ -n "$extra_svcs" ]; then
  say_fail "found unexpected Service(s) in $NS: ${extra_svcs% }; expose model servers through InferencePool rather than creating regular Services"
fi

# 2. InferencePool phoenix-llm-large.
pools=$(k -n "$NS" get inferencepools -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' 2>/dev/null)
pools=${pools% }
case " $pools " in
  *" phoenix-llm-large "*)
    if [ "$pools" != "phoenix-llm-fast phoenix-llm-large" ]; then
      say_fail "namespace $NS should hold only InferencePools phoenix-llm-fast and phoenix-llm-large (found: $pools)"
    fi
    pool_line=$(k -n "$NS" get inferencepools phoenix-llm-large -o jsonpath='{.spec.selector.matchLabels.app}{"|"}{.spec.targetPorts[*].number}{"|"}{.spec.endpointPickerRef.name}{"|"}{.spec.endpointPickerRef.port.number}{"|"}{.spec.endpointPickerRef.failureMode}' 2>/dev/null)
    IFS='|' read -r p_app p_ports p_epp p_epp_port p_mode <<EOT
$pool_line
EOT
    if [ "$p_app" != "phoenix-llm-large" ]; then
      say_fail "InferencePool phoenix-llm-large must select app=phoenix-llm-large (found: ${p_app:-unset})"
    fi
    if [ "$p_ports" != "8080" ]; then
      say_fail "InferencePool phoenix-llm-large must set targetPorts to 8080 (found: ${p_ports:-unset})"
    fi
    if [ "$p_epp" != "phoenix-epp-large" ] || [ "$p_epp_port" != "9002" ]; then
      say_fail "InferencePool phoenix-llm-large must reference endpointPickerRef phoenix-epp-large on port 9002 (found: ${p_epp:-unset}:${p_epp_port:-unset})"
    fi
    if [ "$p_mode" != "FailOpen" ]; then
      say_fail "InferencePool phoenix-llm-large must set endpointPickerRef.failureMode to FailOpen (found: ${p_mode:-FailClose})"
    fi
    p_acc=$(k -n "$NS" get inferencepools phoenix-llm-large -o jsonpath='{.status.parents[*].conditions[?(@.type=="Accepted")].status}' 2>/dev/null)
    p_res=$(k -n "$NS" get inferencepools phoenix-llm-large -o jsonpath='{.status.parents[*].conditions[?(@.type=="ResolvedRefs")].status}' 2>/dev/null)
    if [ "$p_acc" != "True" ] || [ "$p_res" != "True" ]; then
      say_fail "InferencePool phoenix-llm-large is not Accepted/ResolvedRefs by phoenix-edge (Accepted=${p_acc:-unset}, ResolvedRefs=${p_res:-unset})"
    fi
    ;;
  *)
    say_fail "InferencePool phoenix-llm-large not found in namespace $NS"
    ;;
esac

# 3. HTTPRoute phoenix-llm-large routing X-Model-Tier: large to InferencePool phoenix-llm-large.
routes=$(k -n "$NS" get httproutes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' 2>/dev/null)
routes=${routes% }
case " $routes " in
  *" phoenix-llm-large "*)
    if [ "$routes" != "phoenix-llm-fast phoenix-llm-large" ]; then
      say_fail "namespace $NS should hold only HTTPRoutes phoenix-llm-fast and phoenix-llm-large (found: $routes)"
    fi
    r_line=$(k -n "$NS" get httproutes phoenix-llm-large -o jsonpath='{.spec.parentRefs[*].name}{"|"}{.spec.hostnames}' 2>/dev/null)
    IFS='|' read -r r_parents r_hosts <<EOT
$r_line
EOT
    if [ "$r_parents" != "phoenix-edge" ] || [ "$r_hosts" != '["llm.ledger.internal"]' ]; then
      say_fail "HTTPRoute phoenix-llm-large must attach to phoenix-edge for host llm.ledger.internal (found: parentRefs=${r_parents:-unset}, hostnames=${r_hosts:-unset})"
    fi
    r_acc=$(k -n "$NS" get httproutes phoenix-llm-large -o jsonpath='{.status.parents[*].conditions[?(@.type=="Accepted")].status}' 2>/dev/null)
    r_res=$(k -n "$NS" get httproutes phoenix-llm-large -o jsonpath='{.status.parents[*].conditions[?(@.type=="ResolvedRefs")].status}' 2>/dev/null)
    if [ "$r_acc" != "True" ] || [ "$r_res" != "True" ]; then
      say_fail "HTTPRoute phoenix-llm-large is not Accepted/ResolvedRefs by the controller (Accepted=${r_acc:-unset}, ResolvedRefs=${r_res:-unset})"
    fi
    backends=$(k -n "$NS" get httproutes phoenix-llm-large -o jsonpath='{range .spec.rules[*].backendRefs[*]}{.group}:{.kind}:{.name}:{.port}{"\n"}{end}' 2>/dev/null)
    has_infpool=0
    bad_backend=""
    while IFS= read -r b; do
      [ -n "$b" ] || continue
      if [ "$b" = "inference.networking.k8s.io:InferencePool:phoenix-llm-large:8080" ]; then
        has_infpool=1
      else
        bad_backend="$bad_backend$b "
      fi
    done <<EOT
$backends
EOT
    if [ -n "$bad_backend" ]; then
      say_fail "HTTPRoute phoenix-llm-large has unexpected backendRef(s): ${bad_backend% }; route only to InferencePool phoenix-llm-large (group inference.networking.k8s.io, port 8080)"
    elif [ "$has_infpool" -ne 1 ]; then
      say_fail "HTTPRoute phoenix-llm-large must reference backend InferencePool phoenix-llm-large (group inference.networking.k8s.io, kind InferencePool, port 8080)"
    fi
    ;;
  *)
    say_fail "HTTPRoute phoenix-llm-large not found in namespace $NS"
    ;;
esac

# 4. RateLimitPolicy phoenix-llm-large-limit protecting only HTTPRoute phoenix-llm-large.
policies=$(k -n "$NS" get ratelimitpolicies -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' 2>/dev/null)
policies=${policies% }
if [ -z "$policies" ]; then
  say_fail "RateLimitPolicy phoenix-llm-large-limit not found in namespace $NS"
elif [ "$policies" != "phoenix-llm-large-limit" ]; then
  say_fail "namespace $NS should hold only RateLimitPolicy phoenix-llm-large-limit (found: $policies)"
else
  targets=$(k -n "$NS" get ratelimitpolicies phoenix-llm-large-limit -o jsonpath='{range .spec.targetRefs[*]}{.group}|{.kind}|{.name}{" "}{end}' 2>/dev/null)
  targets=${targets% }
  if [ "$targets" != "gateway.networking.k8s.io|HTTPRoute|phoenix-llm-large" ]; then
    say_fail "RateLimitPolicy phoenix-llm-large-limit must target only HTTPRoute phoenix-llm-large (found: ${targets:-none})"
  fi
  rl_line=$(k -n "$NS" get ratelimitpolicies phoenix-llm-large-limit -o jsonpath='{.spec.rateLimit.dryRun}{"|"}{.spec.rateLimit.rejectCode}{"|"}{.spec.rateLimit.local.rules[0].key}{"|"}{.spec.rateLimit.local.rules[0].rate}{"|"}{.spec.rateLimit.local.rules[0].burst}{"|"}{.spec.rateLimit.local.rules[0].noDelay}' 2>/dev/null)
  IFS='|' read -r rl_dry rl_code rl_key rl_rate rl_burst rl_nodelay <<EOT
$rl_line
EOT
  if [ "$rl_dry" = "true" ]; then
    say_fail "RateLimitPolicy phoenix-llm-large-limit has dryRun=true; rate limiting must be enforced, not dry-run"
  fi
  if [ "$rl_code" != "429" ]; then
    say_fail "RateLimitPolicy phoenix-llm-large-limit must set rejectCode to 429 (found: ${rl_code:-unset})"
  fi
  if [ -z "$rl_key" ] || [ "$rl_rate" != "1r/s" ] || [ "$rl_burst" != "1" ] || [ "$rl_nodelay" != "true" ]; then
    say_fail "RateLimitPolicy phoenix-llm-large-limit rule must set a key, rate 1r/s, burst 1 and noDelay true (found: key=${rl_key:-unset}, rate=${rl_rate:-unset}, burst=${rl_burst:-unset}, noDelay=${rl_nodelay:-unset})"
  fi
  rl_acc=$(k -n "$NS" get ratelimitpolicies phoenix-llm-large-limit -o jsonpath='{.status.ancestors[*].conditions[?(@.type=="Accepted")].status}' 2>/dev/null)
  rl_prog=$(k -n "$NS" get ratelimitpolicies phoenix-llm-large-limit -o jsonpath='{.status.ancestors[*].conditions[?(@.type=="Programmed")].status}' 2>/dev/null)
  if [ "$rl_acc" != "True" ] || [ "$rl_prog" != "True" ]; then
    say_fail "RateLimitPolicy phoenix-llm-large-limit is not Accepted/Programmed (Accepted=${rl_acc:-unset}, Programmed=${rl_prog:-unset})"
  fi
fi

# 5. Live behaviour: phoenix-web observes fast tier unthrottled on /v1/chat,
#    /v1/reasoning without X-Model-Tier: large rejected (404), large tier routed
#    to phoenix-llm-large, and parallel large bursts rejected with 429.
if [ "$fail" -eq 0 ]; then
  last=""
  ok=0
  for _ in $(seq 1 15); do
    last=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null)
    case "$last" in
      *' fast=ok(phoenix-llm-fast-'*') fast_burst=ok:4,429:0,err:0 other=fail(404) large=ok(phoenix-llm-large-'*') large_burst=ok:'*',429:'[1-4]',err:0') ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    case "$last" in
      *' fast=ok(phoenix-llm-fast-'*')'*) ;;
      *) say_fail "GET /v1/chat traffic is not answered by a phoenix-llm-fast pod" ;;
    esac
    case "$last" in
      *' fast_burst=ok:4,429:0,err:0 '*) ;;
      *) say_fail "fast tier bursts on /v1/chat must not be rate limited (ensure RateLimitPolicy targets only HTTPRoute phoenix-llm-large)" ;;
    esac
    case "$last" in
      *' other=fail(404) '*) ;;
      *) say_fail "GET /v1/reasoning with X-Model-Tier: standard must return 404 (match exact header X-Model-Tier: large on HTTPRoute phoenix-llm-large)" ;;
    esac
    case "$last" in
      *' large=ok(phoenix-llm-large-'*')'*) ;;
      *) say_fail "GET /v1/reasoning with X-Model-Tier: large is not answered by a phoenix-llm-large pod (check InferencePool failureMode: FailOpen and HTTPRoute URLRewrite to /hostname)" ;;
    esac
    case "$last" in
      *' large_burst=ok:'*',429:'[1-4]',err:0') ;;
      *) say_fail "bursts to /v1/reasoning with X-Model-Tier: large are not returning HTTP 429 rate-limit responses cleanly (err must be 0, 429 must be >= 1)" ;;
    esac
    echo "       phoenix-web's latest line: ${last:-none}"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: InferencePool phoenix-llm-large and HTTPRoute phoenix-llm-large route X-Model-Tier: large with 429 burst protection while fast tier traffic stays unthrottled on phoenix-llm-fast"

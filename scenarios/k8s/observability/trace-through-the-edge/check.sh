#!/usr/bin/env bash
# Grades k8s/observability/trace-through-the-edge. Exit 0 pass, 1 fail. One
# FAIL line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - faking traceparent with a RequestHeaderModifier filter on HTTPRoute
#   - omitting tracing.context (defaults to ignore) or using extract / inject
#     instead of propagate
#   - ratio below 100 or strategy: parent
#   - setting DisableTracing on NginxProxy or pointing exporter elsewhere
#   - recreating NginxProxy without spec.kubernetes (or without nonce)
#   - editing Gateway, HTTPRoute, Deployments, Services, ConfigMap, or removing
#     the controller
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
NS=ledger
OTEL_NS=wren
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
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
valid_traceparent() {
  local tp=$1 tid sid
  printf '%s\n' "$tp" | grep -E '^00-[0-9a-f]{32}-[0-9a-f]{16}-01$' >/dev/null || return 1
  tid=$(printf '%s' "$tp" | cut -d- -f2)
  sid=$(printf '%s' "$tp" | cut -d- -f3)
  [ "$tid" != "00000000000000000000000000000000" ] && [ "$sid" != "0000000000000000" ]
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
gateway_is() { k -n "$2" get gateway "$1" -o jsonpath="{.status.conditions[?(@.type==\"$3\")].status}" 2>/dev/null; }
route_is() { k -n "$2" get httproute "$1" -o jsonpath="{.status.parents[*].conditions[?(@.type==\"$3\")].status}" 2>/dev/null; }

# 1. Collateral: workloads, Services, collector ConfigMap, controller, Gateway
#    and HTTPRoute are untouched.
untouched phoenix-api "$NS" 1
untouched phoenix-web "$NS" 1
untouched wren-otel "$OTEL_NS" 1

ready=$(k -n nginx-gateway get deploy nginx-gateway -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
gclass=$(k get gatewayclass nginx -o jsonpath='{.spec.controllerName}{"|"}{.spec.parametersRef.group}{"|"}{.spec.parametersRef.kind}{"|"}{.spec.parametersRef.name}{"|"}{.spec.parametersRef.namespace}' 2>/dev/null)
if [ "${ready:-0}" -lt 1 ] || [ "$gclass" != "gateway.nginx.org/nginx-gateway-controller|gateway.nginx.org|NginxProxy|nginx-gateway-proxy-config|nginx-gateway" ]; then
  say_fail "the Gateway API controller or GatewayClass nginx was changed or stopped (available=${ready:-0}, class=${gclass:-missing}); it is the platform's and must stay intact"
fi

gws=$(k -n "$NS" get gateway -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' 2>/dev/null)
gw_line=$(k -n "$NS" get gateway phoenix-edge -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}' 2>/dev/null)
if [ "$gw_line" != "$SEV_NONCE|1" ] || [ "${gws% }" != "phoenix-edge" ]; then
  say_fail "Gateway phoenix-edge in $NS was changed, recreated, or joined by another Gateway (gateways: ${gws% }); it was not to be touched"
elif [ "$(gateway_is phoenix-edge "$NS" Programmed)" != "True" ]; then
  say_fail "Gateway phoenix-edge in $NS is not Programmed (check NginxProxy and controller logs)"
fi

routes=$(k -n "$NS" get httproute -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' 2>/dev/null)
rt_line=$(k -n "$NS" get httproute phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}' 2>/dev/null)
if [ "$rt_line" != "$SEV_NONCE|1" ] || [ "${routes% }" != "phoenix-api" ]; then
  say_fail "HTTPRoute phoenix-api in $NS was changed, recreated, or joined by another HTTPRoute (routes: ${routes% }); tracing is configured with NginxProxy and ObservabilityPolicy, not by editing the route"
elif [ "$(route_is phoenix-api "$NS" Accepted)" != "True" ] || [ "$(route_is phoenix-api "$NS" ResolvedRefs)" != "True" ]; then
  say_fail "HTTPRoute phoenix-api in $NS is no longer Accepted and ResolvedRefs (kubectl -n $NS describe httproute phoenix-api)"
fi

api_svc=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$api_svc" != "$SEV_NONCE"'|ClusterIP|{"app":"phoenix-api"}|8080' ]; then
  say_fail "Service phoenix-api in $NS was changed or recreated"
fi

otel_svc=$(k -n "$OTEL_NS" get svc wren-otel -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$otel_svc" != "$SEV_NONCE"'|ClusterIP|{"app":"wren-otel"}|4317' ]; then
  say_fail "Service wren-otel in $OTEL_NS was changed or recreated"
fi

otel_cm_nonce=$(k -n "$OTEL_NS" get cm wren-otel-config -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
otel_cm_data=$(k -n "$OTEL_NS" get cm wren-otel-config -o jsonpath='{.data.config\.yaml}' 2>/dev/null)
if [ "$otel_cm_nonce" != "$SEV_NONCE" ] \
  || ! printf '%s\n' "$otel_cm_data" | grep '0\.0\.0\.0:4317' >/dev/null \
  || ! printf '%s\n' "$otel_cm_data" | grep 'debug' >/dev/null; then
  say_fail "ConfigMap wren-otel-config in $OTEL_NS was changed or recreated; it was not to be touched"
fi

# 2. NginxProxy telemetry: edited in place on nginx-gateway-proxy-config,
#    preserving spec.kubernetes and exporting OTLP/gRPC to wren-otel:4317.
proxy_line=$(k -n nginx-gateway get nginxproxies nginx-gateway-proxy-config \
  -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.kubernetes.service.type}{"|"}{.spec.kubernetes.deployment.container.image.repository}{"|"}{.spec.kubernetes.deployment.replicas}{"|"}{.spec.telemetry.exporter.endpoint}{"|"}{.spec.telemetry.disabledFeatures}' 2>/dev/null)
if [ -z "$proxy_line" ]; then
  say_fail "NginxProxy nginx-gateway-proxy-config in namespace nginx-gateway is missing"
else
  IFS='|' read -r p_nonce p_svctype p_repo p_replicas p_endpoint p_disabled <<EOT
$proxy_line
EOT
  if [ "$p_nonce" != "$SEV_NONCE" ]; then
    say_fail "NginxProxy nginx-gateway-proxy-config in nginx-gateway was recreated instead of edited in place"
  fi
  if [ "$p_svctype" != "NodePort" ] || [ "$p_repo" != "ghcr.io/nginx/nginx-gateway-fabric/nginx" ] || [ "$p_replicas" != "1" ]; then
    say_fail "NginxProxy nginx-gateway-proxy-config lost its spec.kubernetes settings (service.type=${p_svctype:-unset}, image=${p_repo:-unset}, replicas=${p_replicas:-unset}); keep the existing deployment and NodePort service config"
  fi
  case "$p_disabled" in
    *DisableTracing*)
      say_fail "NginxProxy nginx-gateway-proxy-config has DisableTracing in spec.telemetry.disabledFeatures"
      ;;
  esac
  case "$p_endpoint" in
    wren-otel.wren.svc.cluster.local:4317|http://wren-otel.wren.svc.cluster.local:4317|\
    wren-otel.wren.svc:4317|http://wren-otel.wren.svc:4317|\
    wren-otel.wren:4317|http://wren-otel.wren:4317)
      ;;
    "")
      say_fail "NginxProxy nginx-gateway-proxy-config has no spec.telemetry.exporter.endpoint configured; point it at wren-otel.wren.svc.cluster.local:4317"
      ;;
    *)
      say_fail "NginxProxy nginx-gateway-proxy-config exports telemetry to '${p_endpoint}'; it must point at wren-otel in namespace wren on port 4317 (wren-otel.wren.svc.cluster.local:4317)"
      ;;
  esac
fi

# 3. ObservabilityPolicy phoenix-api-tracing in ledger: targets HTTPRoute
#    phoenix-api, ratio 100%, context propagate, Accepted and Programmed.
pol_line=$(k -n "$NS" get observabilitypolicies phoenix-api-tracing \
  -o jsonpath='{.metadata.name}{"|"}{range .spec.targetRefs[*]}{.group}/{.kind}/{.name},{end}{"|"}{.spec.tracing.strategy}{"|"}{.spec.tracing.ratio}{"|"}{.spec.tracing.context}{"|"}{.status.ancestors[*].conditions[?(@.type=="Accepted")].status}{"|"}{.status.ancestors[*].conditions[?(@.type=="Programmed")].status}' 2>/dev/null)
if [ -z "$pol_line" ]; then
  say_fail "there is no ObservabilityPolicy named phoenix-api-tracing in namespace $NS"
else
  IFS='|' read -r pol_name pol_targets pol_strategy pol_ratio pol_context pol_accepted pol_programmed <<EOT
$pol_line
EOT
  if [ "$pol_targets" != "gateway.networking.k8s.io/HTTPRoute/phoenix-api," ]; then
    say_fail "ObservabilityPolicy $pol_name targets '${pol_targets:-none}'; spec.targetRefs must target HTTPRoute phoenix-api in group gateway.networking.k8s.io"
  fi
  if [ "$pol_strategy" != "ratio" ]; then
    say_fail "ObservabilityPolicy $pol_name uses tracing.strategy '${pol_strategy:-unset}'; the brief asks for ratio-based tracing (strategy: ratio)"
  else
    case "$pol_ratio" in
      ""|100) ;;
      *) say_fail "ObservabilityPolicy $pol_name sets tracing.ratio to ${pol_ratio}; trace 100 percent of requests (ratio: 100)" ;;
    esac
  fi
  if [ "$pol_context" != "propagate" ]; then
    case "$pol_context" in
      ""|ignore)
        say_fail "ObservabilityPolicy $pol_name has tracing.context '${pol_context:-unset (defaults to ignore)}', so the gateway does not inject or propagate traceparent headers; set context: propagate"
        ;;
      extract)
        say_fail "ObservabilityPolicy $pol_name has tracing.context 'extract', which reads incoming headers but does not inject traceparent upstream to phoenix-api; set context: propagate"
        ;;
      inject)
        say_fail "ObservabilityPolicy $pol_name has tracing.context 'inject', which overwrites incoming trace contexts with a new trace ID instead of propagating them; set context: propagate"
        ;;
      *)
        say_fail "ObservabilityPolicy $pol_name has tracing.context '${pol_context}'; set context: propagate"
        ;;
    esac
  fi
  case " $pol_accepted " in
    *" True "*) ;;
    *) say_fail "ObservabilityPolicy $pol_name is not Accepted by the controller (kubectl -n $NS describe observabilitypolicy $pol_name)" ;;
  esac
  case " $pol_programmed " in
    *" True "*) ;;
    *) say_fail "ObservabilityPolicy $pol_name is not Programmed in the data plane (kubectl -n $NS describe observabilitypolicy $pol_name)" ;;
  esac
fi

# 4. Behaviour: phoenix-web's last three probe rounds show fresh traceparent
#    injection with distinct trace IDs AND incoming trace propagation with a
#    new gateway child span ID; wren-otel logs the exact matching spans.
if [ "$fail" -eq 0 ]; then
  web_ok=0
  last_line=""
  last_fresh_tid=""
  last_fresh_sid=""
  last_prop_tid=""
  last_prop_parent_sid=""
  last_prop_child_sid=""
  saw_fresh_none=0
  saw_prop_wrong_tid=0
  saw_prop_same_sid=0
  saw_static_tid=0

  for _ in $(seq 1 15); do
    tail_logs=$(k -n "$NS" logs deploy/phoenix-web --tail=3 2>/dev/null)
    good=0
    total=0
    first_fresh_tid=""
    distinct_fresh=0
    saw_fresh_none=0
    saw_prop_wrong_tid=0
    saw_prop_same_sid=0
    saw_static_tid=0

    while IFS= read -r l; do
      [ -n "$l" ] || continue
      total=$(( total + 1 ))
      last_line=$l
      fresh=$(field_of "$l" fresh)
      in_pair=$(field_of "$l" in)
      prop=$(field_of "$l" prop)
      in_tid=${in_pair%/*}
      in_sid=${in_pair#*/}

      line_ok=1
      if ! valid_traceparent "$fresh"; then
        line_ok=0
        if [ "$fresh" = "none" ]; then saw_fresh_none=1; fi
      else
        ftid=$(printf '%s' "$fresh" | cut -d- -f2)
        fsid=$(printf '%s' "$fresh" | cut -d- -f3)
        if [ -z "$first_fresh_tid" ]; then
          first_fresh_tid=$ftid
        elif [ "$ftid" != "$first_fresh_tid" ]; then
          distinct_fresh=1
        fi
        last_fresh_tid=$ftid
        last_fresh_sid=$fsid
      fi

      if ! valid_traceparent "$prop" || [ -z "$in_tid" ] || [ -z "$in_sid" ] || [ "$in_tid" = "$in_pair" ]; then
        line_ok=0
      else
        ptid=$(printf '%s' "$prop" | cut -d- -f2)
        psid=$(printf '%s' "$prop" | cut -d- -f3)
        if [ "$ptid" != "$in_tid" ]; then
          line_ok=0
          saw_prop_wrong_tid=1
        elif [ "$psid" = "$in_sid" ]; then
          line_ok=0
          saw_prop_same_sid=1
        else
          last_prop_tid=$ptid
          last_prop_parent_sid=$in_sid
          last_prop_child_sid=$psid
        fi
      fi

      if [ "$line_ok" -eq 1 ]; then
        good=$(( good + 1 ))
      fi
    done <<EOT
$tail_logs
EOT

    if [ "$total" -eq 3 ] && [ "$good" -eq 3 ]; then
      if [ "$distinct_fresh" -eq 1 ]; then
        web_ok=1
        break
      else
        saw_static_tid=1
      fi
    fi
    sleep 3
  done

  if [ "$web_ok" -ne 1 ]; then
    if [ "$saw_fresh_none" -eq 1 ]; then
      say_fail "phoenix-api still sees no traceparent header on fresh requests through phoenix-edge; latest phoenix-web line: ${last_line:-none}"
    elif [ "$saw_prop_wrong_tid" -eq 1 ]; then
      say_fail "phoenix-edge replaced the caller's trace ID instead of propagating it (check tracing.context: propagate); latest phoenix-web line: ${last_line:-none}"
    elif [ "$saw_prop_same_sid" -eq 1 ]; then
      say_fail "phoenix-edge forwarded the caller's span ID unchanged instead of generating a gateway child span; latest phoenix-web line: ${last_line:-none}"
    elif [ "$saw_static_tid" -eq 1 ]; then
      say_fail "fresh requests through phoenix-edge all carried the same trace ID instead of a new trace per request; latest phoenix-web line: ${last_line:-none}"
    else
      say_fail "phoenix-web's last three probe rounds did not all observe valid W3C traceparent headers; latest line: ${last_line:-none}"
    fi
  else
    # Verify wren-otel received the exact matching spans (both fresh and
    # propagated) from the latest probe round. Wait up to 24 s to cover the
    # default 5 s OTLP batch export interval.
    otel_ok=0
    fresh_found=0
    prop_found=0
    for _ in $(seq 1 8); do
      otel_logs=$(k -n "$OTEL_NS" logs deploy/wren-otel --tail=500 2>/dev/null)
      fresh_found=0
      prop_found=0
      if printf '%s\n' "$otel_logs" | grep -E "Trace ID[[:space:]]*:[[:space:]]*${last_fresh_tid}$" >/dev/null \
        && printf '%s\n' "$otel_logs" | grep -E "^[[:space:]]+ID[[:space:]]*:[[:space:]]*${last_fresh_sid}$" >/dev/null; then
        fresh_found=1
      fi
      if printf '%s\n' "$otel_logs" | grep -E "Trace ID[[:space:]]*:[[:space:]]*${last_prop_tid}$" >/dev/null \
        && printf '%s\n' "$otel_logs" | grep -E "Parent ID[[:space:]]*:[[:space:]]*${last_prop_parent_sid}$" >/dev/null \
        && printf '%s\n' "$otel_logs" | grep -E "^[[:space:]]+ID[[:space:]]*:[[:space:]]*${last_prop_child_sid}$" >/dev/null; then
        prop_found=1
      fi
      if [ "$fresh_found" -eq 1 ] && [ "$prop_found" -eq 1 ]; then
        otel_ok=1
        break
      fi
      sleep 3
    done
    if [ "$otel_ok" -ne 1 ]; then
      say_fail "wren-otel in namespace $OTEL_NS did not log spans matching phoenix-web's latest traceparent headers (fresh=$last_fresh_tid/$last_fresh_sid, prop=$last_prop_tid parent=$last_prop_parent_sid span=$last_prop_child_sid); check NginxProxy telemetry exporter endpoint and kubectl -n $OTEL_NS logs deploy/wren-otel"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-edge propagates W3C traceparent headers to phoenix-api and exports matching OTLP spans to wren-otel"

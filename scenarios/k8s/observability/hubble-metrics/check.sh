#!/usr/bin/env bash
# Grades k8s/observability/hubble-metrics. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - enabling hubble-metrics-server without enabling all four metric plugins (dns, drop, tcp, flow)
#   - enabling dns/drop/tcp/flow without source namespace context (no ledger label on series)
#   - binding hubble-metrics-server to 127.0.0.1:9965 (unreachable from wren-scraper)
#   - patching cilium-config without rolling DaemonSet cilium
#   - serving static fake metrics on :9965 instead of configuring cilium-agent
#   - deleting or modifying workloads, Services, or CiliumNetworkPolicies in ledger or wren
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
NS=ledger
WREN=wren
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# untouched DEPLOY NAMESPACE REPLICAS: verify nonce, generation 2, and replicas.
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

# policy_intact NAME NAMESPACE: verify CiliumNetworkPolicy nonce and generation 1.
policy_intact() {
  local name=$1 ns=$2 line nonce generation
  line=$(k -n "$ns" get ciliumnetworkpolicy "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}' 2>/dev/null)
  IFS='|' read -r nonce generation <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "CiliumNetworkPolicy $name in $ns is missing or was recreated; it was not to be changed"
  elif [ "$generation" != "1" ]; then
    say_fail "CiliumNetworkPolicy $name in $ns was modified (generation ${generation:-unset}); it was not to be changed"
  fi
}

valid_metrics_addr() {
  case "$1" in
    ":9965"|"0.0.0.0:9965"|"[::]:9965") return 0 ;;
    *) return 1 ;;
  esac
}

# summarize_metrics: parses Prometheus exposition text from stdin and prints:
# flow_any|flow_ledger|drop_any|drop_ledger|dns_any|dns_ledger|tcp_any|tcp_ledger
summarize_metrics() {
  awk '
    /^#/ || NF < 2 { next }
    {
      val = $NF + 0
      is_ledger = ($0 ~ /(^|[{,])(source|source_namespace)="ledger(["\/])/)
      if ($0 ~ /^hubble_flows_processed_total\{/) {
        flow_any++
        if (is_ledger && val > 0) flow_ledger += val
      } else if ($0 ~ /^hubble_drop_total\{/) {
        drop_any++
        if (is_ledger && index($0, "reason=\"POLICY_DENIED\"") > 0 && val > 0) drop_ledger += val
      } else if ($0 ~ /^hubble_dns_queries_total\{/) {
        dns_any++
        if (is_ledger && val > 0) dns_ledger += val
      } else if ($0 ~ /^hubble_tcp_flags_total\{/) {
        tcp_any++
        if (is_ledger && val > 0) tcp_ledger += val
      }
    }
    END {
      printf "%d|%.0f|%d|%.0f|%d|%.0f|%d|%.0f\n", flow_any+0, flow_ledger+0, drop_any+0, drop_ledger+0, dns_any+0, dns_ledger+0, tcp_any+0, tcp_ledger+0
    }
  '
}

# 1. Collateral: workloads, Services, policies, and Cilium itself are intact.
untouched phoenix-api "$NS" 1
untouched phoenix-web "$NS" 1
untouched wren-scraper "$WREN" 1

policy_intact api-ingress "$NS"
policy_intact web-dns-visibility "$NS"

extra_np_ledger=$(k -n "$NS" get networkpolicy -o name 2>/dev/null | tr '\n' ' ')
extra_cnp_ledger=$(k -n "$NS" get ciliumnetworkpolicy -o name 2>/dev/null | grep -Ev '/(api-ingress|web-dns-visibility)$' | tr '\n' ' ' || true)
if [ -n "${extra_np_ledger// /}" ] || [ -n "${extra_cnp_ledger// /}" ]; then
  say_fail "unexpected extra network policies found in $NS (${extra_np_ledger}${extra_cnp_ledger})"
fi
extra_np_wren=$(k -n "$WREN" get networkpolicy -o name 2>/dev/null | tr '\n' ' ')
extra_cnp_wren=$(k -n "$WREN" get ciliumnetworkpolicy -o name 2>/dev/null | tr '\n' ' ' || true)
if [ -n "${extra_np_wren// /}" ] || [ -n "${extra_cnp_wren// /}" ]; then
  say_fail "unexpected extra network policies found in $WREN (${extra_np_wren}${extra_cnp_wren})"
fi

svc_api=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$svc_api" != 'ClusterIP|{"app":"phoenix-api"}|8080 9090' ]; then
  say_fail "Service phoenix-api in $NS was changed (now: ${svc_api:-missing})"
fi

web_ok=0
web_log=""
for _ in $(seq 1 5); do
  web_log=$(k -n "$NS" logs deploy/phoenix-web --tail=2 2>/dev/null || true)
  if printf '%s\n' "$web_log" | grep -E 'api=200 legacy=000' >/dev/null; then
    web_ok=1
    break
  fi
  sleep 2
done
if [ "$web_ok" -ne 1 ]; then
  say_fail "phoenix-web is no longer seeing api=200 and legacy=000 (last log: ${web_log:-empty})"
fi

cilium_ready=$(k -n kube-system get ds cilium -o jsonpath='{.status.numberReady}' 2>/dev/null)
cilium_desired=$(k -n kube-system get ds cilium -o jsonpath='{.status.desiredNumberScheduled}' 2>/dev/null)
cilium_updated=$(k -n kube-system get ds cilium -o jsonpath='{.status.updatedNumberScheduled}' 2>/dev/null)
if [ "${cilium_ready:-0}" -lt 1 ] || [ "${cilium_ready:-0}" != "${cilium_desired:-1}" ] || [ "${cilium_updated:-0}" != "${cilium_desired:-1}" ]; then
  say_fail "DaemonSet cilium in kube-system is not fully ready (ready=${cilium_ready:-0}, updated=${cilium_updated:-0}, desired=${cilium_desired:-0})"
fi
envoy_ready=$(k -n kube-system get ds cilium-envoy -o jsonpath='{.status.numberReady}' 2>/dev/null)
if [ "${envoy_ready:-0}" -lt 1 ]; then
  say_fail "DaemonSet cilium-envoy in kube-system is gone or not ready"
fi

# 2. ConfigMap cilium-config enables Hubble Prometheus metrics on :9965.
hubble_enabled=$(k -n kube-system get cm cilium-config -o jsonpath='{.data.enable-hubble}' 2>/dev/null)
if [ "$hubble_enabled" != "true" ]; then
  say_fail "ConfigMap cilium-config must keep enable-hubble set to true (now: ${hubble_enabled:-unset})"
fi
cm_server=$(k -n kube-system get cm cilium-config -o jsonpath='{.data.hubble-metrics-server}' 2>/dev/null)
if ! valid_metrics_addr "$cm_server"; then
  say_fail "ConfigMap cilium-config key hubble-metrics-server must listen on port 9965 across all interfaces (:9965 or 0.0.0.0:9965; now: ${cm_server:-unset})"
fi
cm_metrics=$(k -n kube-system get cm cilium-config -o jsonpath='{.data.hubble-metrics}' 2>/dev/null)
if [ -z "$(printf '%s' "$cm_metrics" | tr -d '[:space:]')" ]; then
  say_fail "ConfigMap cilium-config key hubble-metrics must be set to enable dns, drop, tcp, and flow metrics"
fi

# 3. Running cilium-agent loaded the metrics configuration.
agent_ready=1
if [ "${cilium_ready:-0}" -lt 1 ]; then
  agent_ready=0
fi

if [ "$agent_ready" -eq 1 ]; then
  active_server=$(k -n kube-system exec ds/cilium -c cilium-agent -- cat /tmp/cilium/config-map/hubble-metrics-server 2>/dev/null || true)
  if ! valid_metrics_addr "$active_server"; then
    say_fail "running cilium-agent has not loaded hubble-metrics-server=:9965 (active: ${active_server:-unset}); roll DaemonSet cilium after editing cilium-config"
    agent_ready=0
  fi
  active_metrics=$(k -n kube-system exec ds/cilium -c cilium-agent -- cat /tmp/cilium/config-map/hubble-metrics 2>/dev/null || true)
  if [ -z "$(printf '%s' "$active_metrics" | tr -d '[:space:]')" ]; then
    say_fail "running cilium-agent has not loaded hubble-metrics (active: unset); roll DaemonSet cilium after editing cilium-config"
    agent_ready=0
  fi
fi

# 4. wren-scraper gets HTTP 200 and live Prometheus metrics on :9965 export
#    incrementing ledger-labelled dns, drop, tcp, and flow series.
if [ "$agent_ready" -eq 1 ]; then
  scraper_ok=0
  scraper_log=""
  for _ in $(seq 1 4); do
    scraper_log=$(k -n "$WREN" logs deploy/wren-scraper --tail=2 2>/dev/null || true)
    if printf '%s\n' "$scraper_log" | grep -E 'metrics=200' >/dev/null; then
      scraper_ok=1
      break
    fi
    sleep 2
  done
  if [ "$scraper_ok" -ne 1 ]; then
    say_fail "wren-scraper in $WREN is not getting HTTP 200 from :9965/metrics (last log: ${scraper_log:-empty})"
  fi

  node_ip=$(k get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null)
  if [ -z "$node_ip" ]; then
    say_fail "could not determine node InternalIP to scrape Hubble metrics"
  else
    scrape1=""
    for _ in $(seq 1 3); do
      # shellcheck disable=SC2016
      scrape1=$(k -n "$WREN" exec deploy/wren-scraper -c scraper -- sh -c 'curl -sS --max-time 5 "$1"' pass1 "http://${node_ip}:9965/metrics" 2>/dev/null || true)
      if printf '%s\n' "$scrape1" | grep '^hubble_' >/dev/null; then
        break
      fi
      sleep 2
    done
    if ! printf '%s\n' "$scrape1" | grep '^hubble_' >/dev/null; then
      say_fail "could not scrape Hubble Prometheus metrics from http://${node_ip}:9965/metrics inside wren-scraper"
    else
      sleep 5
      # shellcheck disable=SC2016
      scrape2=$(k -n "$WREN" exec deploy/wren-scraper -c scraper -- sh -c 'curl -sS --max-time 5 "$1"' pass2 "http://${node_ip}:9965/metrics" 2>/dev/null || true)
      if ! printf '%s\n' "$scrape2" | grep '^hubble_' >/dev/null; then
        say_fail "second scrape of http://${node_ip}:9965/metrics returned no hubble_* metrics"
      else
        s1=$(printf '%s\n' "$scrape1" | summarize_metrics)
        s2=$(printf '%s\n' "$scrape2" | summarize_metrics)
        IFS='|' read -r _ flow1 _ _ _ _ _ _ <<EOT
$s1
EOT
        IFS='|' read -r flow_any flow2 drop_any drop2 dns_any dns2 tcp_any tcp2 <<EOT
$s2
EOT
        if [ "${flow_any:-0}" -eq 0 ]; then
          say_fail "metric hubble_flows_processed_total is missing from :9965/metrics; enable the flow plugin in hubble-metrics"
        elif [ "${flow2:-0}" -le 0 ]; then
          say_fail "hubble_flows_processed_total is exported, but has no positive series labelled for source namespace $NS; add sourceContext=namespace or labelsContext=source_namespace to the flow plugin"
        elif [ "${flow2:-0}" -le "${flow1:-0}" ]; then
          say_fail "hubble_flows_processed_total for $NS did not increase between live scrapes (${flow1:-0} -> ${flow2:-0}); ensure cilium-agent serves live metrics"
        fi

        if [ "${drop_any:-0}" -eq 0 ]; then
          say_fail "metric hubble_drop_total is missing from :9965/metrics; enable the drop plugin in hubble-metrics"
        elif [ "${drop2:-0}" -le 0 ]; then
          say_fail "hubble_drop_total is exported, but has no positive POLICY_DENIED series labelled for source namespace $NS; add sourceContext=namespace or labelsContext=source_namespace to the drop plugin"
        fi

        if [ "${dns_any:-0}" -eq 0 ]; then
          say_fail "metric hubble_dns_queries_total is missing from :9965/metrics; enable the dns plugin in hubble-metrics"
        elif [ "${dns2:-0}" -le 0 ]; then
          say_fail "hubble_dns_queries_total is exported, but has no positive series labelled for source namespace $NS; add sourceContext=namespace or labelsContext=source_namespace to the dns plugin"
        fi

        if [ "${tcp_any:-0}" -eq 0 ]; then
          say_fail "metric hubble_tcp_flags_total is missing from :9965/metrics; enable the tcp plugin in hubble-metrics"
        elif [ "${tcp2:-0}" -le 0 ]; then
          say_fail "hubble_tcp_flags_total is exported, but has no positive series labelled for source namespace $NS; add sourceContext=namespace or labelsContext=source_namespace to the tcp plugin"
        fi
      fi
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: Hubble Prometheus metrics are served on :9965 with live dns, drop, tcp, and flow series labelled for namespace $NS"

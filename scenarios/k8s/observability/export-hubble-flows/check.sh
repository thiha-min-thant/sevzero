#!/usr/bin/env bash
# Grades k8s/observability/export-hubble-flows. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - enabling hubble-export-file-path without hubble-export-allowlist (exports FORWARDED + other namespaces)
#   - filtering only by verdict DROPPED without scoping to ledger (exports gameday drops)
#   - filtering only by namespace ledger without verdict DROPPED (exports FORWARDED ledger flows)
#   - patching cilium-config without rolling DaemonSet cilium
#   - writing fake JSON lines manually into /var/run/cilium/hubble/events.log
#   - deleting or modifying the policies, Services, or Deployments in ledger or gameday
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
NS=ledger
GD=gameday
EXPORT_PATH="/var/run/cilium/hubble/events.log"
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

# policy_intact NAME NAMESPACE: verify CiliumNetworkPolicy nonce, generation 1,
# and no extra NetworkPolicies or CiliumNetworkPolicies in that namespace.
policy_intact() {
  local name=$1 ns=$2 line nonce generation other_np other_cnp
  line=$(k -n "$ns" get ciliumnetworkpolicy "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}' 2>/dev/null)
  IFS='|' read -r nonce generation <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "CiliumNetworkPolicy $name in $ns is missing or was recreated; it was not to be changed"
  elif [ "$generation" != "1" ]; then
    say_fail "CiliumNetworkPolicy $name in $ns was modified (generation ${generation:-unset}); it was not to be changed"
  fi
  other_np=$(k -n "$ns" get networkpolicy -o name 2>/dev/null | tr '\n' ' ')
  other_cnp=$(k -n "$ns" get ciliumnetworkpolicy -o name 2>/dev/null | grep -v "/${name}$" | tr '\n' ' ' || true)
  if [ -n "${other_np// /}" ] || [ -n "${other_cnp// /}" ]; then
    say_fail "unexpected extra network policies found in $ns (${other_np}${other_cnp})"
  fi
}

# 1. Collateral: workloads, Services, policies, and Cilium itself are intact.
untouched phoenix-api "$NS" 1
untouched phoenix-web "$NS" 1
untouched wren-target "$GD" 1
untouched wren-probe "$GD" 1

policy_intact api-ingress "$NS"
policy_intact target-ingress "$GD"

svc_api=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$svc_api" != 'ClusterIP|{"app":"phoenix-api"}|8080 9090' ]; then
  say_fail "Service phoenix-api in $NS was changed (now: ${svc_api:-missing})"
fi
svc_target=$(k -n "$GD" get svc wren-target -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$svc_target" != 'ClusterIP|{"app":"wren-target"}|8080 9091' ]; then
  say_fail "Service wren-target in $GD was changed (now: ${svc_target:-missing})"
fi

web_log=$(k -n "$NS" logs deploy/phoenix-web --tail=2 2>/dev/null || true)
if ! printf '%s\n' "$web_log" | grep -E 'api=200 legacy=000' >/dev/null; then
  say_fail "phoenix-web is no longer seeing api=200 and legacy=000 (last log: ${web_log:-empty})"
fi
probe_log=$(k -n "$GD" logs deploy/wren-probe --tail=2 2>/dev/null || true)
if ! printf '%s\n' "$probe_log" | grep -E 'drill=000' >/dev/null; then
  say_fail "wren-probe in $GD is no longer seeing drill=000 (last log: ${probe_log:-empty})"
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

# 2. ConfigMap cilium-config holds the Hubble export path and an allowlist.
hubble_enabled=$(k -n kube-system get cm cilium-config -o jsonpath='{.data.enable-hubble}' 2>/dev/null)
if [ "$hubble_enabled" != "true" ]; then
  say_fail "ConfigMap cilium-config must keep enable-hubble set to true (now: ${hubble_enabled:-unset})"
fi
cm_path=$(k -n kube-system get cm cilium-config -o jsonpath='{.data.hubble-export-file-path}' 2>/dev/null)
if [ "$cm_path" != "$EXPORT_PATH" ]; then
  say_fail "ConfigMap cilium-config key hubble-export-file-path must be $EXPORT_PATH (now: ${cm_path:-unset})"
fi
cm_allow=$(k -n kube-system get cm cilium-config -o jsonpath='{.data.hubble-export-allowlist}' 2>/dev/null)
cm_allow_compact=$(printf '%s' "$cm_allow" | tr -d '[:space:]')
if [ -z "$cm_allow_compact" ] || [ "$cm_allow_compact" = "{}" ] || [ "$cm_allow_compact" = "[]" ]; then
  say_fail "ConfigMap cilium-config key hubble-export-allowlist must be set to filter exported flows (now: ${cm_allow:-unset})"
fi

# 3. Running cilium-agent loaded the export config and holds the export file open.
agent_ready=1
if [ "${cilium_ready:-0}" -lt 1 ]; then
  agent_ready=0
fi

if [ "$agent_ready" -eq 1 ]; then
  active_path=$(k -n kube-system exec ds/cilium -c cilium-agent -- cat /tmp/cilium/config-map/hubble-export-file-path 2>/dev/null || true)
  if [ "$active_path" != "$EXPORT_PATH" ]; then
    say_fail "running cilium-agent has not loaded hubble-export-file-path=$EXPORT_PATH (active: ${active_path:-unset}); roll DaemonSet cilium after editing cilium-config"
    agent_ready=0
  fi

  active_allow=$(k -n kube-system exec ds/cilium -c cilium-agent -- cat /tmp/cilium/config-map/hubble-export-allowlist 2>/dev/null || true)
  active_allow_compact=$(printf '%s' "$active_allow" | tr -d '[:space:]')
  if [ -z "$active_allow_compact" ] || [ "$active_allow_compact" = "{}" ] || [ "$active_allow_compact" = "[]" ]; then
    say_fail "running cilium-agent has not loaded hubble-export-allowlist (active: ${active_allow:-unset}); roll DaemonSet cilium after editing cilium-config"
  fi

  # shellcheck disable=SC2016
  open_fd=$(k -n kube-system exec ds/cilium -c cilium-agent -- sh -c 'pid=$(cat /var/run/cilium/cilium.pid 2>/dev/null); [ -n "$pid" ] && ls -l "/proc/$pid/fd" 2>/dev/null | grep -F "/cilium/hubble/events.log" | grep -v "(deleted)" || true' 2>/dev/null || true)
  if [ -z "$open_fd" ]; then
    say_fail "cilium-agent does not have $EXPORT_PATH open for writing; roll DaemonSet cilium and check cilium-agent logs for exporter errors"
    agent_ready=0
  fi
fi

# 4. Live flow records written during a fresh observation window match ONLY
#    DROPPED flows in namespace ledger (and include real phoenix-web -> phoenix-api:9090 drops).
if [ "$agent_ready" -eq 1 ]; then
  web_pod=$(k -n "$NS" get pods -l app=phoenix-web --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  api_pod=$(k -n "$NS" get pods -l app=phoenix-api --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)

  n1_raw=$(k -n kube-system exec ds/cilium -c cilium-agent -- sh -c 'wc -l < /var/run/cilium/hubble/events.log 2>/dev/null || echo 0' 2>/dev/null || echo 0)
  n1=$(printf '%s' "$n1_raw" | tr -dc '0-9')
  n1=${n1:-0}

  new_lines=""
  for wait_sec in 7 5; do
    sleep "$wait_sec"
    new_lines=$(k -n kube-system exec ds/cilium -c cilium-agent -- tail -n "+$(( n1 + 1 ))" "$EXPORT_PATH" 2>/dev/null || true)
    if [ -n "$(printf '%s' "$new_lines" | tr -d '[:space:]')" ]; then
      break
    fi
  done

  if [ -z "$(printf '%s' "$new_lines" | tr -d '[:space:]')" ]; then
    say_fail "no new flow records were written to $EXPORT_PATH during the observation window; verify hubble-export-allowlist matches dropped traffic in $NS"
  else
    stats=$(printf '%s\n' "$new_lines" | awk -v web="$web_pod" -v api="$api_pod" '
      NF {
        total++
        if (index($0, "\"verdict\":\"DROPPED\"") == 0) {
          bad_verdict++
        }
        found_other = 0
        s = $0
        while (match(s, /"namespace":"[^"]*"/)) {
          m = substr(s, RSTART, RLENGTH)
          if (m != "\"namespace\":\"ledger\"") {
            found_other = 1
            if (other_sample == "") other_sample = m
            break
          }
          s = substr(s, RSTART + RLENGTH)
        }
        if (found_other) {
          other_ns++
        } else if (index($0, "\"namespace\":\"ledger\"") == 0) {
          other_ns++
          if (other_sample == "") other_sample = "missing-ledger"
        }
        if (web != "" && api != "" &&
            index($0, "\"flow\":") > 0 &&
            index($0, "\"verdict\":\"DROPPED\"") > 0 &&
            index($0, "\"namespace\":\"ledger\"") > 0 &&
            index($0, "\"pod_name\":\"" web "\"") > 0 &&
            index($0, "\"pod_name\":\"" api "\"") > 0 &&
            index($0, "\"destination_port\":9090") > 0) {
          matched++
        }
      }
      END {
        printf "%d|%d|%d|%s|%d\n", total+0, bad_verdict+0, other_ns+0, other_sample, matched+0
      }
    ')
    IFS='|' read -r total bad_verdict other_ns other_sample matched <<EOT
$stats
EOT
    if [ "${bad_verdict:-0}" -gt 0 ]; then
      say_fail "exported flow log contains non-DROPPED records ($bad_verdict of $total new lines); restrict hubble-export-allowlist to verdict DROPPED"
    fi
    if [ "${other_ns:-0}" -gt 0 ]; then
      say_fail "exported flow log contains flows outside namespace $NS ($other_ns of $total new lines, sample: ${other_sample:-unknown}); restrict hubble-export-allowlist to namespace $NS"
    fi
    if [ "${matched:-0}" -lt 1 ]; then
      say_fail "exported flow log has no live DROPPED JSON flow from ${web_pod:-phoenix-web} to ${api_pod:-phoenix-api} on port 9090"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: Hubble static flow export is active on cilium-agent and writes only live DROPPED flows for namespace $NS to $EXPORT_PATH"

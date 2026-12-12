#!/usr/bin/env bash
# Grades k8s/networking/fix-kube-proxy-cidr. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; runs on the host with kubectl only,
# written for bash 3.2.
#
# Rejects:
#   - ConfigMap kube-proxy deleted and recreated instead of edited in place
#   - clusterCIDR still mismatched (must be 10.244.0.0/16) or mode not iptables
#   - kubeconfig.conf removed from ConfigMap kube-proxy
#   - DaemonSet kube-proxy spec edited (image/command/args/volume) or recreated
#   - DaemonSet kube-proxy not fully rolled out and Ready
#   - phoenix-api, phoenix-archive, or phoenix-web Deployments/Services altered
#   - phoenix-web not reaching both phoenix-api and phoenix-archive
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
hash_uid() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$1" "$SEV_NONCE" | sha256sum)
  else
    digest=$(printf '%s:%s' "$1" "$SEV_NONCE" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}

ns_hashes=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/api-deploy-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/api-svc-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/archive-deploy-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/archive-svc-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/web-deploy-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/kp-cm-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/kp-ds-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/kp-ds-spec-hash}' 2>/dev/null || true)
IFS='|' read -r want_api_d want_api_s want_arc_d want_arc_s want_web_d want_kp_cm want_kp_ds want_kp_spec <<EOT
$ns_hashes
EOT

untouched_deploy() {
  local name=$1 want_hash=$2 want_reps=$3 line uid gen reps
  line=$(k -n "$NS" get deploy "$name" -o jsonpath='{.metadata.uid}{"|"}{.metadata.generation}{"|"}{.spec.replicas}' 2>/dev/null || true)
  IFS='|' read -r uid gen reps <<EOT
$line
EOT
  if [ -z "$want_hash" ] || [ -z "$uid" ] || [ "$(hash_uid "$uid")" != "$want_hash" ]; then
    say_fail "Deployment $name in $NS was recreated or is missing; leave it untouched"
  elif [ "$gen" != "1" ]; then
    say_fail "Deployment $name in $NS was edited (generation ${gen:-unset}); leave it untouched"
  elif [ "$reps" != "$want_reps" ]; then
    say_fail "Deployment $name in $NS was scaled to ${reps:-0} replicas; expected $want_reps"
  fi
}

untouched_svc() {
  local name=$1 want_hash=$2 line uid svc_type sel ports
  line=$(k -n "$NS" get svc "$name" -o jsonpath='{.metadata.uid}{"|"}{.spec.type}{"|"}{.spec.selector}{"|"}{range .spec.ports[*]}{.protocol}/{.port}/{.targetPort},{end}' 2>/dev/null || true)
  IFS='|' read -r uid svc_type sel ports <<EOT
$line
EOT
  if [ -z "$want_hash" ] || [ -z "$uid" ] || [ "$(hash_uid "$uid")" != "$want_hash" ]; then
    say_fail "Service $name in $NS was recreated or is missing; leave it untouched"
  elif [ "$svc_type" != "ClusterIP" ] || [ "$sel" != "{\"app\":\"$name\"}" ]; then
    say_fail "Service $name in $NS was modified; leave it untouched"
  else
    case "$ports" in
      'TCP/8080/8080,'|'TCP/8080/http,') ;;
      *) say_fail "Service $name in $NS ports were modified ($ports); leave it untouched" ;;
    esac
  fi
}

# 1. Collateral: workloads and Services in ledger are untouched.
untouched_deploy phoenix-api "$want_api_d" 1
untouched_deploy phoenix-archive "$want_arc_d" 1
untouched_deploy phoenix-web "$want_web_d" 1
untouched_svc phoenix-api "$want_api_s"
untouched_svc phoenix-archive "$want_arc_s"

# 2. ConfigMap kube-proxy in kube-system: edited in place, kubeconfig.conf
#    intact, mode is iptables, clusterCIDR is 10.244.0.0/16.
cm_uid=$(k -n kube-system get cm kube-proxy -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
cm_conf=$(k -n kube-system get cm kube-proxy -o jsonpath='{.data.config\.conf}' 2>/dev/null || true)
cm_kcfg=$(k -n kube-system get cm kube-proxy -o jsonpath='{.data.kubeconfig\.conf}' 2>/dev/null || true)
if [ -z "$cm_uid" ]; then
  say_fail "ConfigMap kube-proxy in kube-system is missing"
else
  if [ -z "$want_kp_cm" ] || [ "$(hash_uid "$cm_uid")" != "$want_kp_cm" ]; then
    say_fail "ConfigMap kube-proxy in kube-system was recreated instead of edited in place"
  fi
  if [ -z "$cm_kcfg" ]; then
    say_fail "ConfigMap kube-proxy in kube-system is missing data[\"kubeconfig.conf\"]; keep kubeconfig.conf intact"
  fi
  if ! printf '%s\n' "$cm_conf" | grep -E '^[[:space:]]*kind:[[:space:]]*KubeProxyConfiguration[[:space:]]*$' >/dev/null; then
    say_fail "ConfigMap kube-proxy's config.conf is not a valid KubeProxyConfiguration document"
  else
    mode_count=$(printf '%s\n' "$cm_conf" | grep -cE '^[[:space:]]*mode:[[:space:]]*' || true)
    if [ "${mode_count:-0}" -ne 1 ]; then
      say_fail "ConfigMap kube-proxy's config.conf has ${mode_count:-0} mode: entries; set exactly one mode: iptables line"
    else
      mode_val=$(printf '%s\n' "$cm_conf" | awk '/^[[:space:]]*mode:[[:space:]]*/ { sub(/^[[:space:]]*mode:[[:space:]]*/, ""); sub(/[[:space:]]*(#.*)?$/, ""); gsub(/^["'\'']|["'\'']$/, ""); print; exit }')
      if [ "$mode_val" != "iptables" ]; then
        say_fail "ConfigMap kube-proxy's config.conf has mode '${mode_val:-empty}'; set mode to iptables"
      fi
    fi

    cidr_count=$(printf '%s\n' "$cm_conf" | grep -cE '^[[:space:]]*clusterCIDR:[[:space:]]*' || true)
    if [ "${cidr_count:-0}" -ne 1 ]; then
      say_fail "ConfigMap kube-proxy's config.conf has ${cidr_count:-0} clusterCIDR: entries; set clusterCIDR to 10.244.0.0/16"
    else
      cidr_val=$(printf '%s\n' "$cm_conf" | awk '/^[[:space:]]*clusterCIDR:[[:space:]]*/ { sub(/^[[:space:]]*clusterCIDR:[[:space:]]*/, ""); sub(/[[:space:]]*(#.*)?$/, ""); gsub(/^["'\'']|["'\'']$/, ""); print; exit }')
      if [ "$cidr_val" != "10.244.0.0/16" ]; then
        say_fail "ConfigMap kube-proxy's config.conf has clusterCIDR '${cidr_val:-empty}'; set clusterCIDR to 10.244.0.0/16"
      fi
    fi
  fi
fi

# 3. DaemonSet kube-proxy in kube-system: original object, unchanged image,
#    command, args, and ConfigMap mount; rollout complete and Ready.
ds_line=$(k -n kube-system get ds kube-proxy \
  -o jsonpath='{.metadata.uid}{"|"}{.spec.template.spec.containers[0].image}{"|"}{.spec.template.spec.containers[0].command}{"|"}{.spec.template.spec.containers[0].args}{"|"}{.spec.template.spec.volumes[?(@.name=="kube-proxy")].configMap.name}{"|"}{.status.desiredNumberScheduled}{"|"}{.status.updatedNumberScheduled}{"|"}{.status.numberReady}{"|"}{.status.currentNumberScheduled}' 2>/dev/null || true)
ds_desired=""
if [ -z "$ds_line" ]; then
  say_fail "DaemonSet kube-proxy in kube-system is missing"
else
  IFS='|' read -r ds_uid ds_image ds_cmd ds_args ds_cm ds_desired ds_updated ds_ready ds_current <<EOT
$ds_line
EOT
  if [ -z "$want_kp_ds" ] || [ "$(hash_uid "$ds_uid")" != "$want_kp_ds" ]; then
    say_fail "DaemonSet kube-proxy in kube-system was recreated; keep the original DaemonSet and restart it"
  fi
  if [ -z "$want_kp_spec" ] || [ "$(hash_uid "$ds_image|$ds_cmd|$ds_args")" != "$want_kp_spec" ]; then
    say_fail "DaemonSet kube-proxy's image, command, or args were changed; fix ConfigMap kube-proxy instead of editing the DaemonSet spec"
  fi
  if [ "$ds_cm" != "kube-proxy" ]; then
    say_fail "DaemonSet kube-proxy's kube-proxy volume no longer mounts ConfigMap kube-proxy (now: ${ds_cm:-none})"
  fi
  if [ "${ds_desired:-0}" -lt 1 ] || [ "$ds_updated" != "$ds_desired" ] || [ "$ds_ready" != "$ds_desired" ] || [ "$ds_current" != "$ds_desired" ]; then
    say_fail "DaemonSet kube-proxy is not fully rolled out and Ready (desired=${ds_desired:-0}, updated=${ds_updated:-0}, ready=${ds_ready:-0}, current=${ds_current:-0})"
  fi
fi

# 4. Live kube-proxy pod: Running, Ready, using iptables Proxier.
if [ "$fail" -eq 0 ]; then
  pod_ready=0
  kp_pod=""
  for _ in $(seq 1 10); do
    kp_lines=$(k -n kube-system get pods -l k8s-app=kube-proxy \
      -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.status.phase}{"|"}{.status.containerStatuses[0].ready}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
    terminating=0
    running_ready=0
    cand_pod=""
    while IFS='|' read -r p_del p_phase p_rdy p_name; do
      [ -n "$p_name" ] || continue
      if [ -n "$p_del" ]; then
        terminating=1
      elif [ "$p_phase" = "Running" ] && [ "$p_rdy" = "true" ]; then
        running_ready=$(( running_ready + 1 ))
        cand_pod=$p_name
      fi
    done <<EOT
$kp_lines
EOT
    if [ "$terminating" -eq 0 ] && [ "$running_ready" -eq "$ds_desired" ] && [ -n "$cand_pod" ]; then
      pod_ready=1
      kp_pod=$cand_pod
      break
    fi
    sleep 2
  done

  if [ "$pod_ready" -ne 1 ]; then
    say_fail "kube-proxy pods in kube-system have not settled to $ds_desired Running/Ready pod(s)"
  else
    kp_logs=$(k -n kube-system logs "$kp_pod" 2>/dev/null || true)
    if ! printf '%s\n' "$kp_logs" | grep 'Using iptables Proxier' >/dev/null; then
      say_fail "kube-proxy pod $kp_pod logs do not report 'Using iptables Proxier'"
    fi
  fi
fi

# 5. Live behaviour: phoenix-web's last three probe rounds reach both phoenix-api
#    and phoenix-archive via their ClusterIP Services.
if [ "$fail" -eq 0 ]; then
  web_ok=0
  last_line=""
  for _ in $(seq 1 12); do
    tail_logs=$(k -n "$NS" logs deploy/phoenix-web --tail=3 2>/dev/null || true)
    good=0
    total=0
    while IFS= read -r l; do
      [ -n "$l" ] || continue
      total=$(( total + 1 ))
      last_line=$l
      if printf '%s\n' "$l" | grep -E 'api=ok\(phoenix-api-[a-z0-9-]+\) archive=ok\(phoenix-archive-[a-z0-9-]+\)$' >/dev/null; then
        good=$(( good + 1 ))
      fi
    done <<EOT
$tail_logs
EOT
    if [ "$total" -eq 3 ] && [ "$good" -eq 3 ]; then
      web_ok=1
      break
    fi
    sleep 2
  done
  if [ "$web_ok" -ne 1 ]; then
    say_fail "phoenix-web's last three probe rounds did not all succeed on both phoenix-api and phoenix-archive; latest line: ${last_line:-none}"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: kube-proxy ConfigMap repaired (mode=iptables, clusterCIDR=10.244.0.0/16), ds/kube-proxy rolled cleanly, and phoenix-web reaches both phoenix-api and phoenix-archive"

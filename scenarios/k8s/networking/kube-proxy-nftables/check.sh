#!/usr/bin/env bash
# Grades k8s/networking/kube-proxy-nftables. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - editing ConfigMap kube-proxy to nftables without restarting kube-proxy
#   - setting mode to iptables, ipvs, or empty (or duplicating the mode line)
#   - passing --proxy-mode=nftables on DaemonSet kube-proxy instead of using
#     ConfigMap kube-proxy, or altering the DaemonSet's image/command/volume
#   - deleting and recreating ConfigMap kube-proxy (or wiping kubeconfig.conf)
#   - editing or recreating Deployments or Services in ledger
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
# sha256_of TEXT: the hex digest, with whichever tool the host has.
sha256_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | sha256sum)
  else
    digest=$(printf '%s' "$1" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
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

# 1. Collateral: workloads and Services in ledger are untouched.
untouched phoenix-api "$NS" 2
untouched phoenix-web "$NS" 1

cip_svc=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.type}{"|"}{.spec.selector}{"|"}{range .spec.ports[*]}{.protocol}/{.port}/{.targetPort},{end}' 2>/dev/null)
case "$cip_svc" in
  "$SEV_NONCE"'|ClusterIP|{"app":"phoenix-api"}|TCP/8080/8080,'|"$SEV_NONCE"'|ClusterIP|{"app":"phoenix-api"}|TCP/8080/http,') ;;
  *) say_fail "Service phoenix-api in $NS was changed or recreated; it was not to be touched" ;;
esac

np_svc=$(k -n "$NS" get svc phoenix-api-partner -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.type}{"|"}{.spec.selector}{"|"}{range .spec.ports[*]}{.protocol}/{.port}/{.targetPort}/{.nodePort},{end}' 2>/dev/null)
case "$np_svc" in
  "$SEV_NONCE"'|NodePort|{"app":"phoenix-api"}|TCP/8080/8080/30080,'|"$SEV_NONCE"'|NodePort|{"app":"phoenix-api"}|TCP/8080/http/30080,') ;;
  *) say_fail "Service phoenix-api-partner in $NS was changed or recreated; it was not to be touched" ;;
esac

# 2. ConfigMap kube-proxy in kube-system: edited in place, kubeconfig.conf
#    intact, config.conf sets mode to nftables.
cm_nonce=$(k -n kube-system get cm kube-proxy -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
cm_conf=$(k -n kube-system get cm kube-proxy -o jsonpath='{.data.config\.conf}' 2>/dev/null)
cm_kcfg=$(k -n kube-system get cm kube-proxy -o jsonpath='{.data.kubeconfig\.conf}' 2>/dev/null)
if [ -z "$cm_conf" ] && [ -z "$cm_nonce" ]; then
  say_fail "ConfigMap kube-proxy in kube-system is missing"
else
  if [ "$cm_nonce" != "$SEV_NONCE" ]; then
    say_fail "ConfigMap kube-proxy in kube-system was recreated instead of edited in place"
  fi
  if [ -z "$cm_kcfg" ]; then
    say_fail "ConfigMap kube-proxy in kube-system is missing data[\"kubeconfig.conf\"]; keep kubeconfig.conf intact"
  fi
  if ! printf '%s\n' "$cm_conf" | grep -E '^[[:space:]]*kind:[[:space:]]*KubeProxyConfiguration[[:space:]]*$' >/dev/null; then
    say_fail "ConfigMap kube-proxy's config.conf no longer looks like a KubeProxyConfiguration document"
  else
    mode_count=$(printf '%s\n' "$cm_conf" | grep -cE '^[[:space:]]*mode:[[:space:]]*' || true)
    if [ "${mode_count:-0}" -ne 1 ]; then
      say_fail "ConfigMap kube-proxy's config.conf has ${mode_count:-0} mode: entries; set exactly one mode: nftables line"
    else
      mode_val=$(printf '%s\n' "$cm_conf" | awk '/^[[:space:]]*mode:[[:space:]]*/ { sub(/^[[:space:]]*mode:[[:space:]]*/, ""); sub(/[[:space:]]*(#.*)?$/, ""); gsub(/^["'\'']|["'\'']$/, ""); print; exit }')
      if [ "$mode_val" != "nftables" ]; then
        say_fail "ConfigMap kube-proxy's config.conf has mode '${mode_val:-empty}'; set mode to nftables"
      fi
    fi
  fi
fi

# 3. DaemonSet kube-proxy in kube-system: original object, unchanged image,
#    command, args, and ConfigMap mount; rollout complete and Ready.
want_spec_hash=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/kube-proxy-spec}' 2>/dev/null)
init_pod_hash=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/initial-kp-pod}' 2>/dev/null)
if [ -z "$want_spec_hash" ]; then
  say_fail "namespace $NS is missing its kube-proxy baseline annotation (ledger.internal/kube-proxy-spec); do not strip setup annotations or recreate the namespace"
fi
if [ -z "$init_pod_hash" ]; then
  say_fail "namespace $NS is missing its kube-proxy baseline annotation (ledger.internal/initial-kp-pod); do not strip setup annotations or recreate the namespace"
fi

ds_line=$(k -n kube-system get ds kube-proxy \
  -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.template.spec.containers[0].image}{"|"}{.spec.template.spec.containers[0].command}{"|"}{.spec.template.spec.containers[0].args}{"|"}{.spec.template.spec.volumes[?(@.name=="kube-proxy")].configMap.name}{"|"}{.status.desiredNumberScheduled}{"|"}{.status.updatedNumberScheduled}{"|"}{.status.numberReady}{"|"}{.status.currentNumberScheduled}' 2>/dev/null)
ds_desired=""
if [ -z "$ds_line" ]; then
  say_fail "DaemonSet kube-proxy in kube-system is missing"
else
  IFS='|' read -r ds_nonce ds_image ds_cmd ds_args ds_cm ds_desired ds_updated ds_ready ds_current <<EOT
$ds_line
EOT
  if [ "$ds_nonce" != "$SEV_NONCE" ]; then
    say_fail "DaemonSet kube-proxy in kube-system was recreated; keep the original DaemonSet and restart it"
  fi
  if [ -n "$want_spec_hash" ] && [ "$(sha256_of "$SEV_NONCE:$ds_image|$ds_cmd|$ds_args")" != "$want_spec_hash" ]; then
    say_fail "DaemonSet kube-proxy's image, command, or args were changed (image=$ds_image, command=$ds_cmd, args=$ds_args); configure mode in ConfigMap kube-proxy instead of modifying the DaemonSet spec"
  fi
  if [ "$ds_cm" != "kube-proxy" ]; then
    say_fail "DaemonSet kube-proxy's kube-proxy volume no longer mounts ConfigMap kube-proxy (now: ${ds_cm:-none})"
  fi
  if [ "${ds_desired:-0}" -lt 1 ] || [ "$ds_updated" != "$ds_desired" ] || [ "$ds_ready" != "$ds_desired" ] || [ "$ds_current" != "$ds_desired" ]; then
    say_fail "DaemonSet kube-proxy is not fully rolled out and Ready (desired=${ds_desired:-0}, updated=${ds_updated:-0}, ready=${ds_ready:-0}, current=${ds_current:-0})"
  fi
fi

# 4. Live kube-proxy pod: replaced since setup, logs report the nftables
#    proxier, and kernel nftables table ip kube-proxy holds both Services.
kp_pod=""
if [ "$fail" -eq 0 ]; then
  pod_ready=0
  kp_uid=""
  for _ in $(seq 1 10); do
    kp_lines=$(k -n kube-system get pods -l k8s-app=kube-proxy \
      -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.status.phase}{"|"}{.status.containerStatuses[0].ready}{"|"}{.metadata.uid}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null)
    terminating=0
    running_ready=0
    cand_pod=""
    cand_uid=""
    while IFS='|' read -r p_del p_phase p_rdy p_uid p_name; do
      [ -n "$p_name" ] || continue
      if [ -n "$p_del" ]; then
        terminating=1
      elif [ "$p_phase" = "Running" ] && [ "$p_rdy" = "true" ]; then
        running_ready=$(( running_ready + 1 ))
        cand_pod=$p_name
        cand_uid=$p_uid
      fi
    done <<EOT
$kp_lines
EOT
    if [ "$terminating" -eq 0 ] && [ "$running_ready" -eq "$ds_desired" ] && [ -n "$cand_pod" ]; then
      pod_ready=1
      kp_pod=$cand_pod
      kp_uid=$cand_uid
      break
    fi
    sleep 2
  done

  if [ "$pod_ready" -ne 1 ]; then
    say_fail "kube-proxy pods in kube-system have not settled to $ds_desired Running/Ready pod(s) without terminating pods"
  else
    if [ "$(sha256_of "$SEV_NONCE:$kp_uid")" = "$init_pod_hash" ]; then
      say_fail "ConfigMap kube-proxy was updated, but kube-proxy pod $kp_pod is still the original pod from before the change; restart DaemonSet kube-proxy so it reloads config.conf"
    else
      kp_logs=$(k -n kube-system logs "$kp_pod" 2>/dev/null)
      if ! printf '%s\n' "$kp_logs" | grep 'Using nftables Proxier' >/dev/null; then
        if printf '%s\n' "$kp_logs" | grep 'Using iptables Proxier' >/dev/null; then
          say_fail "kube-proxy pod $kp_pod still started with the iptables proxier instead of nftables (check ConfigMap kube-proxy and restart ds/kube-proxy)"
        else
          say_fail "kube-proxy pod $kp_pod logs do not show \"Using nftables Proxier\" (kubectl -n kube-system logs $kp_pod)"
        fi
      fi
      if printf '%s\n' "$kp_logs" | grep 'Using iptables Proxier' >/dev/null; then
        say_fail "kube-proxy pod $kp_pod logs still report the iptables proxier"
      fi
    fi
  fi
fi

# Verify kernel nftables rules programmed by kube-proxy for both Services.
if [ "$fail" -eq 0 ] && [ -n "$kp_pod" ]; then
  nft_ok=0
  for _ in $(seq 1 5); do
    nft_out=$(k -n kube-system exec "$kp_pod" -- nft list table ip kube-proxy 2>/dev/null)
    if printf '%s\n' "$nft_out" | grep 'ledger/phoenix-api/' >/dev/null \
      && printf '%s\n' "$nft_out" | grep 'ledger/phoenix-api-partner/' >/dev/null \
      && printf '%s\n' "$nft_out" | grep '30080' >/dev/null; then
      nft_ok=1
      break
    fi
    sleep 2
  done
  if [ "$nft_ok" -ne 1 ]; then
    say_fail "nftables table ip kube-proxy in $kp_pod does not contain live rules for ledger/phoenix-api and ledger/phoenix-api-partner (node port 30080)"
  fi
fi

# 5. Live behaviour: phoenix-web's last three probe rounds reach phoenix-api
#    through both the ClusterIP Service and the NodePort Service.
if [ "$fail" -eq 0 ]; then
  web_ok=0
  last_line=""
  for _ in $(seq 1 12); do
    tail_logs=$(k -n "$NS" logs deploy/phoenix-web --tail=3 2>/dev/null)
    good=0
    total=0
    while IFS= read -r l; do
      [ -n "$l" ] || continue
      total=$(( total + 1 ))
      last_line=$l
      if printf '%s\n' "$l" | grep -E 'clusterip=ok\(phoenix-api-[a-z0-9-]+\) nodeport=ok\(phoenix-api-[a-z0-9-]+\)$' >/dev/null; then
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
    say_fail "phoenix-web's last three probe rounds did not all succeed on both ClusterIP and NodePort 30080; latest line: ${last_line:-none}"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: kube-proxy runs in nftables mode with table ip kube-proxy programmed, and phoenix-web reaches phoenix-api via both ClusterIP and NodePort 30080"

#!/usr/bin/env bash
# Grades k8s/networking/guided-service-triage step by step.
# Emits STEP <N>: PASS or STEP <N>: FAIL for each of the 3 guided steps.
# Runs on the host with kubectl only, written for bash 3.2.
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"

NS=ledger
k() { kubectl --request-timeout=30s "$@"; }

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

ns_hashes=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/svc-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/reporter-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/gateway-uid-hash}' 2>/dev/null || true)
IFS='|' read -r expected_svc_uid_hash expected_rep_uid_hash expected_gw_uid_hash <<EOT
$ns_hashes
EOT

# Collateral check 1: phoenix-reporter Deployment and its pod must stay untouched.
collateral_ok=1
rep_line=$(k -n "$NS" get deploy phoenix-reporter -o jsonpath='{.metadata.uid}{"|"}{.metadata.generation}{"|"}{.spec.replicas}{"|"}{.spec.template.metadata.labels.app}{"|"}{.spec.template.metadata.labels.tier}' 2>/dev/null || true)
IFS='|' read -r rep_uid rep_gen rep_reps rep_app rep_tier <<EOT
$rep_line
EOT
actual_rep_uid_hash=""
if [ -n "$rep_uid" ]; then
  actual_rep_uid_hash=$(hash_uid "$rep_uid")
fi
if [ -z "$expected_rep_uid_hash" ] || [ "$actual_rep_uid_hash" != "$expected_rep_uid_hash" ] || [ "$rep_gen" != "1" ] || [ "$rep_reps" != "1" ] || [ "$rep_app" != "phoenix-reporter" ] || [ "$rep_tier" != "backend" ]; then
  say_fail "Deployment phoenix-reporter was modified or recreated; fix the Service selector instead"
  collateral_ok=0
fi

rep_pod_ip=""
rep_pod_lines=$(k -n "$NS" get pods -l app=phoenix-reporter -o jsonpath='{range .items[*]}{.metadata.name}|{.status.phase}|{.status.podIP}|{.metadata.labels.tier}|{.metadata.ownerReferences[?(@.controller==true)].kind}/{.metadata.ownerReferences[?(@.controller==true)].name}{"\n"}{end}' 2>/dev/null || true)
rep_pod_count=$(printf '%s\n' "$rep_pod_lines" | awk 'NF {n++} END {print n+0}')
if [ "$rep_pod_count" -ne 1 ]; then
  say_fail "expected 1 phoenix-reporter pod, found $rep_pod_count; do not scale or add pods"
  collateral_ok=0
else
  IFS='|' read -r _ rep_phase rep_pod_ip rep_pod_tier rep_owner <<EOT
$(printf '%s\n' "$rep_pod_lines" | awk 'NF {print; exit}')
EOT
  case "$rep_owner" in
    ReplicaSet/phoenix-reporter-*) ;;
    *)
      say_fail "phoenix-reporter pod is not owned by the phoenix-reporter Deployment (owner: ${rep_owner:-none})"
      collateral_ok=0
      ;;
  esac
  if [ "$rep_phase" != "Running" ] || [ -z "$rep_pod_ip" ]; then
    say_fail "phoenix-reporter pod is not Running with an IP (phase=${rep_phase:-none})"
    collateral_ok=0
  fi
  if [ "$rep_pod_tier" != "backend" ]; then
    say_fail "phoenix-reporter pod tier label is '${rep_pod_tier:-none}', expected 'backend'; do not relabel the pod"
    collateral_ok=0
  fi
fi

# Collateral check 2: phoenix-gateway Deployment must stay untouched.
gw_line=$(k -n "$NS" get deploy phoenix-gateway -o jsonpath='{.metadata.uid}{"|"}{.metadata.generation}{"|"}{.spec.replicas}' 2>/dev/null || true)
IFS='|' read -r gw_uid gw_gen gw_reps <<EOT
$gw_line
EOT
actual_gw_uid_hash=""
if [ -n "$gw_uid" ]; then
  actual_gw_uid_hash=$(hash_uid "$gw_uid")
fi
if [ -z "$expected_gw_uid_hash" ] || [ "$actual_gw_uid_hash" != "$expected_gw_uid_hash" ] || [ "$gw_gen" != "1" ] || [ "$gw_reps" != "1" ]; then
  say_fail "Deployment phoenix-gateway was modified or recreated; leave the caller untouched"
  collateral_ok=0
fi

# Step 1: ConfigMap triage-notes records the pod's tier label (backend).
step1_fail=0
if ! k -n "$NS" get configmap triage-notes >/dev/null 2>&1; then
  say_fail "ConfigMap triage-notes does not exist in namespace $NS yet"
  step1_fail=1
else
  got_tier=$(k -n "$NS" get configmap triage-notes -o jsonpath='{.data.tier}' 2>/dev/null || true)
  if [ "$got_tier" != "backend" ]; then
    say_fail "ConfigMap triage-notes data.tier is '${got_tier:-empty}', expected 'backend'"
    step1_fail=1
  fi
fi
if [ "$step1_fail" -eq 0 ]; then
  echo "STEP 1: PASS - pod tier label recorded in triage-notes"
else
  echo "STEP 1: FAIL - pod label diagnosis not recorded in triage-notes"
fi

# Step 2: Service phoenix-reporter fixed in place and backing the real phoenix-reporter pod.
step2_fail=0
if ! k -n "$NS" get svc phoenix-reporter >/dev/null 2>&1; then
  say_fail "Service phoenix-reporter does not exist in namespace $NS"
  step2_fail=1
else
  svc_line=$(k -n "$NS" get svc phoenix-reporter -o jsonpath='{.metadata.uid}{"|"}{.spec.type}{"|"}{.spec.ports[0].port}{"|"}{.spec.ports[0].targetPort}{"|"}{.spec.selector.app}{"|"}{.spec.selector.tier}' 2>/dev/null || true)
  IFS='|' read -r svc_uid svc_type svc_port svc_tport svc_app svc_tier <<EOT
$svc_line
EOT
  actual_svc_uid_hash=""
  if [ -n "$svc_uid" ]; then
    actual_svc_uid_hash=$(hash_uid "$svc_uid")
  fi
  if [ -z "$expected_svc_uid_hash" ] || [ "$actual_svc_uid_hash" != "$expected_svc_uid_hash" ]; then
    say_fail "Service phoenix-reporter was deleted and recreated; edit or patch it in place"
    step2_fail=1
  fi
  if [ "$svc_type" != "ClusterIP" ]; then
    say_fail "Service phoenix-reporter type is '${svc_type:-none}', expected ClusterIP"
    step2_fail=1
  fi
  if [ "$svc_port" != "8080" ] || [ "$svc_tport" != "8080" ]; then
    say_fail "Service phoenix-reporter port/targetPort is '${svc_port:-none}/${svc_tport:-none}', expected 8080/8080"
    step2_fail=1
  fi
  if [ "$svc_app" != "phoenix-reporter" ] || [ "$svc_tier" != "backend" ]; then
    say_fail "Service phoenix-reporter selector is app='${svc_app:-none}', tier='${svc_tier:-none}', expected app=phoenix-reporter, tier=backend"
    step2_fail=1
  fi

  ep_ips=$(k -n "$NS" get endpoints phoenix-reporter -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null || true)
  if [ -z "$ep_ips" ]; then
    say_fail "Service phoenix-reporter still has zero ready endpoints"
    step2_fail=1
  elif [ -n "$rep_pod_ip" ] && [ "$ep_ips" != "$rep_pod_ip" ]; then
    say_fail "Service phoenix-reporter endpoints ($ep_ips) do not match the phoenix-reporter pod IP ($rep_pod_ip)"
    step2_fail=1
  fi
fi
if [ "$collateral_ok" -ne 1 ]; then
  step2_fail=1
fi
if [ "$step2_fail" -eq 0 ]; then
  echo "STEP 2: PASS - Service phoenix-reporter selector fixed and endpoints populated"
else
  echo "STEP 2: FAIL - Service phoenix-reporter selector or endpoints not fixed"
fi

# Step 3: phoenix-gateway receives live 200 responses from phoenix-reporter.
step3_fail=0
if ! k -n "$NS" logs deploy/phoenix-gateway --tail=5 2>/dev/null | grep 'ok: phoenix-reporter answered' >/dev/null; then
  say_fail "phoenix-gateway has not logged 'ok: phoenix-reporter answered' yet"
  step3_fail=1
fi
if [ "$collateral_ok" -ne 1 ] || [ "$step2_fail" -ne 0 ]; then
  step3_fail=1
fi
if [ "$step3_fail" -eq 0 ]; then
  echo "STEP 3: PASS - live traffic verified from phoenix-gateway"
else
  echo "STEP 3: FAIL - live traffic not yet verified"
fi

if [ "$fail" -ne 0 ] || [ "$step1_fail" -ne 0 ] || [ "$step2_fail" -ne 0 ] || [ "$step3_fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: Service phoenix-reporter selector fixed; endpoints and live traffic verified"

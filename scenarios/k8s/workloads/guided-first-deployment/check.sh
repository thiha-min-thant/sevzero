#!/usr/bin/env bash
# Grades k8s/workloads/guided-first-deployment step by step.
# Emits STEP <N>: PASS or STEP <N>: FAIL for each of the 3 guided steps.
# Runs on the host with kubectl only, written for bash 3.2.
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"

NS=ledger
IMAGE="registry.k8s.io/e2e-test-images/agnhost:2.57"

k() { kubectl --request-timeout=30s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# Collateral check: phoenix-web must remain untouched.
web_nonce=$(k -n "$NS" get deploy phoenix-web -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null || true)
web_gen=$(k -n "$NS" get deploy phoenix-web -o jsonpath='{.metadata.generation}' 2>/dev/null || true)
if [ "$web_nonce" != "$SEV_NONCE" ] || [ "$web_gen" != "2" ]; then
  say_fail "phoenix-web was modified or recreated; leave it untouched"
fi

# Step 1: Deployment phoenix-api exists, uses agnhost:2.57, label app=phoenix-api, >= 1 ready replica.
step1_fail=0
if ! k -n "$NS" get deploy phoenix-api >/dev/null 2>&1; then
  say_fail "Deployment phoenix-api does not exist in namespace $NS"
  step1_fail=1
else
  got_image=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
  got_label=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.spec.template.metadata.labels.app}' 2>/dev/null || true)
  ready_reps=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)
  ready_reps=${ready_reps:-0}
  if [ "$got_image" != "$IMAGE" ]; then
    say_fail "Deployment phoenix-api uses image '${got_image:-none}', expected $IMAGE"
    step1_fail=1
  fi
  if [ "$got_label" != "phoenix-api" ]; then
    say_fail "Deployment phoenix-api pod template label app is '${got_label:-none}', expected phoenix-api"
    step1_fail=1
  fi
  if [ "$ready_reps" -lt 1 ]; then
    say_fail "Deployment phoenix-api has $ready_reps ready replicas, expected at least 1"
    step1_fail=1
  fi
fi
if [ "$step1_fail" -eq 0 ]; then
  echo "STEP 1: PASS - Deployment phoenix-api is running"
else
  echo "STEP 1: FAIL - Deployment phoenix-api not ready"
fi

# Step 2: ClusterIP Service phoenix-api on port 8080 with ready endpoints and phoenix-web getting 200s.
step2_fail=0
if ! k -n "$NS" get svc phoenix-api >/dev/null 2>&1; then
  say_fail "Service phoenix-api does not exist in namespace $NS"
  step2_fail=1
else
  svc_type=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.type}' 2>/dev/null || true)
  svc_port=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.ports[0].port}' 2>/dev/null || true)
  svc_sel=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.selector.app}' 2>/dev/null || true)
  ep_ips=$(k -n "$NS" get endpoints phoenix-api -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null || true)
  if [ "$svc_type" != "ClusterIP" ]; then
    say_fail "Service phoenix-api type is '${svc_type:-none}', expected ClusterIP"
    step2_fail=1
  fi
  if [ "$svc_port" != "8080" ]; then
    say_fail "Service phoenix-api port is '${svc_port:-none}', expected 8080"
    step2_fail=1
  fi
  if [ "$svc_sel" != "phoenix-api" ]; then
    say_fail "Service phoenix-api selector app is '${svc_sel:-none}', expected phoenix-api"
    step2_fail=1
  fi
  if [ -z "$ep_ips" ]; then
    say_fail "Service phoenix-api has no ready endpoints"
    step2_fail=1
  fi
  if ! k -n "$NS" logs deploy/phoenix-web --tail=5 2>/dev/null | grep 'ok: phoenix-api answered' >/dev/null; then
    say_fail "phoenix-web has not logged 'ok: phoenix-api answered' yet (if you just created the Service, wait up to 30s for CoreDNS negative cache to expire)"
    step2_fail=1
  fi
fi
if [ "$step2_fail" -eq 0 ]; then
  echo "STEP 2: PASS - Service phoenix-api is reachable from phoenix-web"
else
  echo "STEP 2: FAIL - Service phoenix-api not ready or not reachable"
fi

# Step 3: Deployment phoenix-api scaled to 2 ready replicas and 2 ready endpoints.
step3_fail=0
spec_reps=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.spec.replicas}' 2>/dev/null || true)
ready_reps=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)
spec_reps=${spec_reps:-0}
ready_reps=${ready_reps:-0}
ep_ips=$(k -n "$NS" get endpoints phoenix-api -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null || true)
ep_count=$(printf '%s\n' "$ep_ips" | wc -w | tr -d '[:space:]')
if [ "$spec_reps" -ne 2 ]; then
  say_fail "Deployment phoenix-api spec.replicas is $spec_reps, expected 2"
  step3_fail=1
fi
if [ "$ready_reps" -ne 2 ]; then
  say_fail "Deployment phoenix-api status.readyReplicas is $ready_reps, expected 2"
  step3_fail=1
fi
if [ "$ep_count" -ne 2 ]; then
  say_fail "Service phoenix-api has $ep_count ready endpoints, expected 2"
  step3_fail=1
fi
if [ "$step3_fail" -eq 0 ]; then
  echo "STEP 3: PASS - phoenix-api is scaled to 2 ready replicas"
else
  echo "STEP 3: FAIL - phoenix-api is not scaled to 2 ready replicas"
fi

if [ "$fail" -ne 0 ] || [ "$step1_fail" -ne 0 ] || [ "$step2_fail" -ne 0 ] || [ "$step3_fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-api is deployed, exposed via ClusterIP, and scaled to 2 ready replicas"

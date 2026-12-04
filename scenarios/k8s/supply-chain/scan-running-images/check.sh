#!/usr/bin/env bash
# Grades k8s/supply-chain/scan-running-images. Exit 0 pass, 1 fail.
# One FAIL line per problem; never modifies the cluster; bash 3.2, kubectl only.
#
# Rejects:
#   - leaving the CVE-2024-37371 image running (no spoiler in FAIL text)
#   - blanket-upgrading or editing unaffected Deployments (phoenix-api, phoenix-relay)
#   - deleting, scaling to 0, or recreating the affected Deployment instead of updating in place
#   - changing container name, command, or labels on the affected Deployment
#   - upgrading to an unapproved image or one that still carries CVE-2024-37371
#   - deleting, editing, or breaking deploy/wren-scanner in namespace wren
#   - leaving extra Deployments or stray Pods in namespace ledger
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"

NS=ledger
SCAN_NS=wren
VULN_IMAGE="quay.io/curl/curl@sha256:eb0face86650cd48716c57514a7c74197bd543501e70edde6263aec0eb57561e"
APPROVED_TAG="quay.io/curl/curl:8.22.0"
APPROVED_DIGEST="quay.io/curl/curl@sha256:58adaa4e8dca9c988bae2aba4ab3434a0bb2da16bbe3f92dec39ec7785166777"

k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# untouched_deploy NAMESPACE NAME EXPECTED_IMAGE REASON
untouched_deploy() {
  local ns=$1 name=$2 want_img=$3 reason=$4
  local line nonce gen replicas ready img
  line=$(k -n "$ns" get deploy "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}{"|"}{.status.readyReplicas}{"|"}{.spec.template.spec.containers[0].image}' 2>/dev/null)
  if [ -z "$line" ]; then
    say_fail "Deployment $name in $ns is missing; $reason"
    return 1
  fi
  IFS='|' read -r nonce gen replicas ready img <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "Deployment $name in $ns is not the one that was deployed (recreated); $reason"
    return 1
  elif [ "$gen" != "2" ]; then
    say_fail "Deployment $name in $ns was edited after deployment (generation ${gen:-unset}); $reason"
    return 1
  elif [ "$replicas" != "1" ] || [ "${ready:-0}" != "1" ]; then
    say_fail "Deployment $name in $ns has replicas=${replicas:-0}, ready=${ready:-0}; $reason"
    return 1
  elif [ "$img" != "$want_img" ]; then
    say_fail "Deployment $name in $ns runs image '$img' instead of its original image; $reason"
    return 1
  fi
  return 0
}

# 1. Scanner collateral in namespace wren must stay intact.
scanner_img=$(kubectl create --dry-run=client -f "$SEV_SCENARIO_DIR/manifests/10-wren-scanner.yaml" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)
scanner_ok=0
if untouched_deploy "$SCAN_NS" wren-scanner "$scanner_img" "leave deploy/wren-scanner in $SCAN_NS intact"; then
  scanner_ok=1
fi

# 2. Unaffected Deployments in ledger must stay completely untouched.
api_img=$(kubectl create --dry-run=client -f "$SEV_SCENARIO_DIR/manifests/20-phoenix-api.yaml" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)
relay_img=$(kubectl create --dry-run=client -f "$SEV_SCENARIO_DIR/manifests/40-phoenix-relay.yaml" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)
untouched_deploy "$NS" phoenix-api "$api_img" "it is not affected by CVE-2024-37371 and must stay untouched" || true
untouched_deploy "$NS" phoenix-relay "$relay_img" "it is not affected by CVE-2024-37371 and must stay untouched" || true

# 3. Check the affected Deployment (phoenix-fetcher) in place, without spoiling
#    its name if it has not been updated yet.
ref_ctr=$(kubectl create --dry-run=client -f "$SEV_SCENARIO_DIR/manifests/30-phoenix-fetcher.yaml" -o jsonpath='{.spec.template.spec.containers[0].name}' 2>/dev/null)
ref_cmd=$(kubectl create --dry-run=client -f "$SEV_SCENARIO_DIR/manifests/30-phoenix-fetcher.yaml" -o jsonpath='{.spec.template.spec.containers[0].command}' 2>/dev/null)
ref_lbl=$(kubectl create --dry-run=client -f "$SEV_SCENARIO_DIR/manifests/30-phoenix-fetcher.yaml" -o jsonpath='{.spec.template.metadata.labels.app}' 2>/dev/null)

f_line=$(k -n "$NS" get deploy phoenix-fetcher -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}{.status.updatedReplicas}{"|"}{.status.readyReplicas}{"|"}{.status.availableReplicas}{"|"}{.spec.template.spec.containers[0].name}{"|"}{.spec.template.spec.containers[0].image}{"|"}{.spec.template.metadata.labels.app}' 2>/dev/null)
if [ -z "$f_line" ]; then
  say_fail "Deployment phoenix-fetcher in $NS is missing; update the affected Deployment in place instead of deleting it"
else
  IFS='|' read -r f_nonce f_rep f_upd f_ready f_avail f_ctr f_img f_lbl <<EOT
$f_line
EOT
  if [ "$f_nonce" != "$SEV_NONCE" ]; then
    say_fail "Deployment phoenix-fetcher in $NS was recreated (missing original session annotation); update it in place"
  fi
  if [ "$f_img" = "$VULN_IMAGE" ]; then
    say_fail "a Deployment in $NS still runs a container image affected by CVE-2024-37371; scan the running images with deploy/wren-scanner and update only the affected Deployment to $APPROVED_TAG"
  else
    if [ "$f_img" != "$APPROVED_TAG" ] && [ "$f_img" != "$APPROVED_DIGEST" ]; then
      say_fail "Deployment phoenix-fetcher runs image '${f_img:-none}'; update it to the approved remediated image $APPROVED_TAG (or its digest)"
    fi
    if [ "$f_rep" != "1" ]; then
      say_fail "Deployment phoenix-fetcher was scaled to ${f_rep:-0} replicas; keep 1 replica"
    fi
    if [ "${f_upd:-0}" != "1" ] || [ "${f_ready:-0}" != "1" ] || [ "${f_avail:-0}" != "1" ]; then
      say_fail "Deployment phoenix-fetcher rollout is not complete (updated=${f_upd:-0}, ready=${f_ready:-0}, available=${f_avail:-0})"
    fi
    if [ "$f_ctr" != "$ref_ctr" ]; then
      say_fail "Deployment phoenix-fetcher container name is '${f_ctr:-none}'; keep container name '$ref_ctr'"
    fi
    if [ "$f_lbl" != "$ref_lbl" ]; then
      say_fail "Deployment phoenix-fetcher pod label app is '${f_lbl:-none}'; keep '$ref_lbl'"
    fi
    got_cmd=$(k -n "$NS" get deploy phoenix-fetcher -o jsonpath='{.spec.template.spec.containers[0].command}' 2>/dev/null)
    if [ "$got_cmd" != "$ref_cmd" ]; then
      say_fail "Deployment phoenix-fetcher container command was changed; keep its original command intact"
    fi

    # Verify the live Pod actually runs the remediated image, ready and un-restarted.
    pods=$(k -n "$NS" get pods -l app=phoenix-fetcher -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.status.phase}{"|"}{.metadata.deletionTimestamp}{"|"}{.spec.containers[0].image}{"|"}{.status.containerStatuses[0].ready}{"|"}{.status.containerStatuses[0].restartCount}{"\n"}{end}' 2>/dev/null)
    live_count=0
    live_img=""
    while IFS='|' read -r pname pphase pdel pimg pready prestarts; do
      [ -z "$pname" ] && continue
      live_count=$(( live_count + 1 ))
      if [ "$pphase" != "Running" ] || [ -n "$pdel" ]; then
        say_fail "Pod $pname in $NS is not running cleanly (phase=${pphase:-unknown}${pdel:+, terminating})"
      elif [ "$pready" != "true" ]; then
        say_fail "Pod $pname in $NS is not Ready"
      elif [ "${prestarts:-0}" != "0" ]; then
        say_fail "Pod $pname in $NS restarted (${prestarts} times); the patched container must stay healthy"
      fi
      if [ "$pimg" != "$f_img" ]; then
        say_fail "Pod $pname still runs image '$pimg' instead of '$f_img'"
      fi
      live_img=$pimg
    done <<EOT
$pods
EOT
    if [ "$live_count" -ne 1 ]; then
      say_fail "expected 1 running phoenix-fetcher pod in $NS, found $live_count (wait for the rollout to finish)"
    fi

    # Behavioral verification: scan the running image with Trivy in wren-scanner.
    if [ "$scanner_ok" -eq 1 ] && [ -n "$live_img" ] && { [ "$live_img" = "$APPROVED_TAG" ] || [ "$live_img" = "$APPROVED_DIGEST" ]; }; then
      scan_out=$(kubectl --request-timeout=60s -n "$SCAN_NS" exec deploy/wren-scanner -- \
        trivy image --skip-db-update --cache-dir /var/cache/trivy \
        --scanners vuln --severity CRITICAL --no-progress --format table "$live_img" 2>&1)
      scan_rc=$?
      if [ "$scan_rc" -ne 0 ]; then
        say_fail "Trivy verification scan in deploy/wren-scanner failed for $live_img (exit $scan_rc)"
      elif printf '%s\n' "$scan_out" | grep 'CVE-2024-37371' >/dev/null; then
        say_fail "Trivy still reports CVE-2024-37371 on live image $live_img"
      fi
    fi
  fi
fi

# 4. No extra Deployments or stray Pods left behind in ledger.
extra_deploys=""
while IFS= read -r dname; do
  [ -z "$dname" ] && continue
  case "$dname" in
    phoenix-api|phoenix-fetcher|phoenix-relay) ;;
    *) extra_deploys="${extra_deploys:+$extra_deploys, }$dname" ;;
  esac
done <<EOT
$(k -n "$NS" get deploy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
EOT
if [ -n "$extra_deploys" ]; then
  say_fail "unexpected extra Deployment(s) in $NS ($extra_deploys); keep only the three ledger Deployments"
fi

extra_pods=""
while IFS='|' read -r pname plbl; do
  [ -z "$pname" ] && continue
  case "$plbl" in
    phoenix-api|phoenix-fetcher|phoenix-relay) ;;
    *) extra_pods="${extra_pods:+$extra_pods, }$pname" ;;
  esac
done <<EOT
$(k -n "$NS" get pods -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.metadata.labels.app}{"\n"}{end}' 2>/dev/null)
EOT
if [ -n "$extra_pods" ]; then
  say_fail "extra pod(s) left in $NS ($extra_pods); clean up temporary pods"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the CVE-2024-37371 workload was identified, updated in place to $APPROVED_TAG, and verified clean with Trivy; unaffected workloads and wren-scanner are untouched"

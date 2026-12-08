#!/usr/bin/env bash
# Grades k8s/resources/build-limit-range. Exit 0 pass, 1 fail. One FAIL line
# per problem; never modifies the cluster; bash 3.2-compatible.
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

ns_nonce=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
if [ "$ns_nonce" != "$SEV_NONCE" ]; then
  say_fail "namespace $NS is missing or was recreated; keep the existing namespace"
fi

# 1. LimitRange with Container defaults: 200m/128Mi limits, 100m/64Mi requests.
lr_lines=$(k -n "$NS" get limitrange \
  -o jsonpath='{range .items[*].spec.limits[*]}{.type}{"|"}{.default.cpu}{"|"}{.default.memory}{"|"}{.defaultRequest.cpu}{"|"}{.defaultRequest.memory}{"\n"}{end}' 2>/dev/null)
lr_ok=0
while IFS='|' read -r ltype def_cpu def_mem req_cpu req_mem; do
  if [ "$ltype" = "Container" ] && [ "$def_cpu" = "200m" ] && [ "$def_mem" = "128Mi" ] && [ "$req_cpu" = "100m" ] && [ "$req_mem" = "64Mi" ]; then
    lr_ok=1
    break
  fi
done <<EOT
$lr_lines
EOT
if [ "$lr_ok" -ne 1 ]; then
  say_fail "no LimitRange in $NS sets Container default cpu=200m/memory=128Mi and defaultRequest cpu=100m/memory=64Mi"
fi

# 2. ResourceQuota spec + status: pods=4, limits.cpu=1, limits.memory=512Mi,
# and active usage recorded in status.used.
rq_lines=$(k -n "$NS" get resourcequota \
  -o jsonpath='{range .items[*]}{.spec.hard.pods}{"|"}{.spec.hard.limits\.cpu}{"|"}{.spec.hard.limits\.memory}{"|"}{.status.hard.pods}{"|"}{.status.hard.limits\.cpu}{"|"}{.status.hard.limits\.memory}{"|"}{.status.used.pods}{"|"}{.status.used.limits\.cpu}{"|"}{.status.used.limits\.memory}{"\n"}{end}' 2>/dev/null)
rq_spec_ok=0
rq_status_ok=0
while IFS='|' read -r spods scpu smem hpods hcpu hmem upods ucpu umem; do
  if [ "$spods" = "4" ] && { [ "$scpu" = "1" ] || [ "$scpu" = "1000m" ]; } && [ "$smem" = "512Mi" ]; then
    rq_spec_ok=1
    if [ "$hpods" = "4" ] && { [ "$hcpu" = "1" ] || [ "$hcpu" = "1000m" ]; } && [ "$hmem" = "512Mi" ] \
       && [ "${upods:-0}" -ge 2 ] && [ -n "$ucpu" ] && [ "$ucpu" != "0" ] && [ -n "$umem" ] && [ "$umem" != "0" ]; then
      rq_status_ok=1
      break
    fi
  fi
done <<EOT
$rq_lines
EOT
if [ "$rq_spec_ok" -ne 1 ]; then
  say_fail "no ResourceQuota in $NS caps pods=4, limits.cpu=1, and limits.memory=512Mi"
elif [ "$rq_status_ok" -ne 1 ]; then
  say_fail "ResourceQuota status in $NS does not yet reflect the hard caps and active pod usage"
fi

# 3. Deployment ledger-worker: 2/2 ready replicas and NO explicit container
# resources in the pod template (so LimitRange must have injected them).
dep_replicas=$(k -n "$NS" get deploy ledger-worker -o jsonpath='{.spec.replicas}' 2>/dev/null)
if [ -z "$dep_replicas" ]; then
  say_fail "Deployment ledger-worker was not found in namespace $NS"
else
  if [ "$dep_replicas" != "2" ]; then
    say_fail "Deployment ledger-worker has spec.replicas=${dep_replicas}; expected 2"
  fi

  dep_req=$(k -n "$NS" get deploy ledger-worker -o jsonpath='{.spec.template.spec.containers[*].resources.requests}' 2>/dev/null)
  dep_lim=$(k -n "$NS" get deploy ledger-worker -o jsonpath='{.spec.template.spec.containers[*].resources.limits}' 2>/dev/null)
  if [ -n "$dep_req" ] || [ -n "$dep_lim" ]; then
    say_fail "Deployment ledger-worker specifies explicit container resources in its pod template; omit them so the LimitRange injects defaults"
  fi

  ready_replicas=0
  i=0
  while [ "$i" -lt 10 ]; do
    ready_replicas=$(k -n "$NS" get deploy ledger-worker -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
    if [ "${ready_replicas:-0}" = "2" ]; then
      break
    fi
    sleep 2
    i=$(( i + 1 ))
  done
  if [ "${ready_replicas:-0}" != "2" ]; then
    say_fail "Deployment ledger-worker has ${ready_replicas:-0}/2 ready replicas"
  fi

  # 4. Verify both running pods of ledger-worker are Running, Ready, and have
  # the LimitRange-injected requests and limits.
  pod_lines=$(k -n "$NS" get pods \
    -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"|"}{.status.phase}{"|"}{.status.containerStatuses[0].ready}{"|"}{.spec.containers[0].resources.requests.cpu}{"|"}{.spec.containers[0].resources.requests.memory}{"|"}{.spec.containers[0].resources.limits.cpu}{"|"}{.spec.containers[0].resources.limits.memory}{"\n"}{end}' 2>/dev/null | grep '^|ledger-worker-' || true)

  pod_count=0
  bad_pods=0
  if [ -n "$pod_lines" ]; then
    while IFS='|' read -r _ pname phase pready prcpu prmem plcpu plmem; do
      [ -n "$pname" ] || continue
      pod_count=$(( pod_count + 1 ))
      if [ "$phase" != "Running" ] || [ "$pready" != "true" ]; then
        say_fail "pod $pname is not Running and Ready (phase=${phase:-none}, ready=${pready:-false})"
        bad_pods=$(( bad_pods + 1 ))
      elif [ "$prcpu" != "100m" ] || [ "$prmem" != "64Mi" ] || [ "$plcpu" != "200m" ] || [ "$plmem" != "128Mi" ]; then
        say_fail "pod $pname does not have the LimitRange-injected resources (requests=${prcpu:-none}/${prmem:-none}, limits=${plcpu:-none}/${plmem:-none})"
        bad_pods=$(( bad_pods + 1 ))
      fi
    done <<EOT
$pod_lines
EOT
  fi
  if [ "$pod_count" -ne 2 ] && [ "$bad_pods" -eq 0 ]; then
    say_fail "expected 2 active ledger-worker pods, found $pod_count"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: LimitRange, ResourceQuota, and 2-replica ledger-worker with defaulted resources are active in $NS"

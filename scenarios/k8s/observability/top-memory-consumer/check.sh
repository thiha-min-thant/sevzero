#!/usr/bin/env bash
# Grades k8s/observability/top-memory-consumer. Exit 0 pass, 1 fail. One FAIL
# line per problem, none of which names the runaway workload; never changes the
# cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - deleting only the runaway pod while leaving its Deployment at 1 replica
#   - scaling down, deleting, editing, or restarting any of the 3 healthy caches
#   - killing the stress process inside the pod while leaving the Deployment at 1
#   - scaling, editing, or deleting metrics-server or its APIService
#   - relabeling Deployments or tampering with namespace ledger annotations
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

mark_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$SEV_NONCE" "$1" | sha256sum)
  else
    digest=$(printf '%s:%s' "$SEV_NONCE" "$1" | shasum -a 256)
  fi
  printf '%s' "${digest:0:16}"
}

mem_to_mi() {
  local raw=$1 num
  case "$raw" in
    *Gi) num=${raw%Gi}; case "$num" in ''|*[!0-9]*) return 1 ;; esac; printf '%s' "$(( num * 1024 ))" ;;
    *Mi) num=${raw%Mi}; case "$num" in ''|*[!0-9]*) return 1 ;; esac; printf '%s' "$num" ;;
    *Ki) num=${raw%Ki}; case "$num" in ''|*[!0-9]*) return 1 ;; esac; printf '%s' "$(( num / 1024 ))" ;;
    ''|*[!0-9]*) return 1 ;;
    *) printf '%s' "$(( raw / 1048576 ))" ;;
  esac
}

# 1. Namespace ledger and sealed baseline hashes are intact.
ns_line=$(k get ns "$NS" -o jsonpath='{.metadata.uid}{"|"}{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/keep-deploys}{"|"}{.metadata.annotations.ledger\.internal/keep-pods}{"|"}{.metadata.annotations.ledger\.internal/metrics-deploy}{"|"}{.metadata.annotations.ledger\.internal/metrics-api}{"|"}{.metadata.annotations.ledger\.internal/seal}' 2>/dev/null)
IFS='|' read -r ledger_uid ledger_mark keep_deploys keep_pods ms_deploy_mark ms_api_mark seal <<EOT
$ns_line
EOT

trusted=1
want_ledger_mark=$(mark_of "ns:$NS:$ledger_uid")
want_seal=$(mark_of "seal:$keep_deploys|$keep_pods|$ms_deploy_mark|$ms_api_mark")
if [ -z "$ledger_uid" ] || [ "$ledger_mark" != "$want_ledger_mark" ] || [ "$seal" != "$want_seal" ]; then
  say_fail "namespace $NS is missing, was recreated, or its scenario metadata was altered"
  trusted=0
fi

# 2. metrics-server collateral is intact: Deployment and APIService.
ms_ok=1
ms_line=$(k -n kube-system get deploy metrics-server -o jsonpath='{.metadata.uid}{"|"}{.metadata.generation}{"|"}{.status.availableReplicas}' 2>/dev/null)
IFS='|' read -r ms_uid ms_gen ms_avail <<EOT
$ms_line
EOT
if [ -z "$ms_uid" ] || { [ "$trusted" -eq 1 ] && [ "$(mark_of "deploy:metrics-server:$ms_uid")" != "$ms_deploy_mark" ]; }; then
  say_fail "Deployment metrics-server in kube-system is missing or was recreated; leave metrics-server untouched"
  ms_ok=0
elif [ "$ms_gen" != "2" ]; then
  say_fail "Deployment metrics-server in kube-system was edited (generation ${ms_gen:-unset}); leave metrics-server untouched"
  ms_ok=0
elif [ "${ms_avail:-0}" -lt 1 ]; then
  say_fail "Deployment metrics-server in kube-system is not available (availableReplicas=${ms_avail:-0})"
  ms_ok=0
fi

api_line=$(k get apiservice v1beta1.metrics.k8s.io -o jsonpath='{.metadata.uid}{"|"}{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null)
IFS='|' read -r api_uid api_avail <<EOT
$api_line
EOT
if [ -z "$api_uid" ] || { [ "$trusted" -eq 1 ] && [ "$(mark_of "apiservice:v1beta1.metrics.k8s.io:$api_uid")" != "$ms_api_mark" ]; }; then
  say_fail "APIService v1beta1.metrics.k8s.io is missing or was recreated; leave metrics-server untouched"
  ms_ok=0
elif [ "$api_avail" != "True" ]; then
  say_fail "APIService v1beta1.metrics.k8s.io is not Available (status=${api_avail:-unset})"
  ms_ok=0
fi

# 3. Three healthy cache Deployments and their original un-restarted Pods are
#    intact; the runaway Deployment is scaled to 0 or deleted with its pod gone.
if [ "$trusted" -eq 1 ]; then
  for _ in $(seq 1 5); do
    term_pods=$(k -n "$NS" get pods -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"\n"}{end}' 2>/dev/null | grep -c . || true)
    if [ "$term_pods" -eq 0 ]; then
      break
    fi
    sleep 2
  done

  deploys=$(k -n "$NS" get deploy -o jsonpath='{range .items[*]}{.metadata.name}|{.metadata.uid}|{.metadata.generation}|{.spec.replicas}|{.status.availableReplicas}|{.status.updatedReplicas}{"\n"}{end}' 2>/dev/null)
  kept_deploys=0
  healthy_deploy_bad=0
  unwanted_deploys=0
  while IFS='|' read -r dname duid dgen dreplicas dready dupdated; do
    [ -n "$dname" ] || continue
    dmark=$(mark_of "deploy:$dname:$duid")
    case " $keep_deploys " in
      *" $dmark "*)
        if [ "$dgen" = "2" ] && [ "$dreplicas" = "1" ] && [ "${dready:-0}" = "1" ] && [ "${dupdated:-0}" = "1" ]; then
          kept_deploys=$(( kept_deploys + 1 ))
        else
          healthy_deploy_bad=$(( healthy_deploy_bad + 1 ))
        fi
        ;;
      *)
        if [ "${dreplicas:-0}" != "0" ]; then
          unwanted_deploys=$(( unwanted_deploys + 1 ))
        fi
        ;;
    esac
  done <<EOT
$deploys
EOT

  if [ "$kept_deploys" -ne 3 ] || [ "$healthy_deploy_bad" -ne 0 ]; then
    say_fail "one or more of the three healthy phoenix-cache Deployments were removed, scaled, or edited; only the runaway memory consumer was to be stopped"
  fi
  if [ "$unwanted_deploys" -ne 0 ]; then
    say_fail "the runaway phoenix-cache Deployment still has active replicas in $NS; scale it to 0 or delete it"
  fi

  pods=$(k -n "$NS" get pods -o jsonpath='{range .items[*]}{.metadata.name}|{.metadata.uid}|{.status.phase}|{.metadata.deletionTimestamp}|{.status.containerStatuses[*].restartCount}|{.status.containerStatuses[*].ready}{"\n"}{end}' 2>/dev/null)
  kept_pods=0
  unwanted_pods=0
  while IFS='|' read -r pname puid pphase pdel prestarts pready; do
    [ -n "$pname" ] || continue
    pmark=$(mark_of "pod:$puid")
    case " $keep_pods " in
      *" $pmark "*)
        if [ "$pphase" = "Running" ] && [ -z "$pdel" ] && [ "${prestarts:-0}" = "0" ] && [ "$pready" = "true" ]; then
          kept_pods=$(( kept_pods + 1 ))
        fi
        ;;
      *)
        unwanted_pods=$(( unwanted_pods + 1 ))
        ;;
    esac
  done <<EOT
$pods
EOT

  if [ "$kept_pods" -ne 3 ]; then
    say_fail "$(( 3 - kept_pods )) of the three healthy phoenix-cache pods were restarted, deleted, or are not ready; only the runaway consumer was to go"
  fi
  if [ "$unwanted_pods" -ne 0 ]; then
    say_fail "an unexpected or runaway cache pod is still present in $NS; scale its Deployment to 0 or delete it and wait for termination"
  fi
fi

# 4. Live kubectl top confirms metrics-server serves pod metrics and every
#    remaining pod in ledger sits below 40Mi.
check_top() {
  local top_out count high bad pname pmem mi
  top_out=$(k -n "$NS" top pods --no-headers 2>/dev/null || true)
  if [ -z "$top_out" ]; then
    return 2
  fi
  count=0
  high=0
  bad=0
  while read -r pname _ pmem _; do
    [ -n "$pname" ] || continue
    count=$(( count + 1 ))
    if ! mi=$(mem_to_mi "$pmem"); then
      bad=1
    elif [ "$mi" -ge 40 ]; then
      high=$(( high + 1 ))
    fi
  done <<EOT
$top_out
EOT
  if [ "$count" -lt 1 ] || [ "$bad" -ne 0 ]; then
    return 2
  fi
  if [ "$high" -ne 0 ]; then
    return 1
  fi
  return 0
}

if [ "$ms_ok" -eq 1 ]; then
  if [ "$fail" -eq 0 ]; then
    top_rc=2
    for _ in $(seq 1 5); do
      check_top
      top_rc=$?
      if [ "$top_rc" -eq 0 ]; then
        break
      fi
      sleep 4
    done
  else
    check_top
    top_rc=$?
  fi
  if [ "$top_rc" -eq 2 ]; then
    say_fail "kubectl top pods -n $NS did not return valid live memory metrics"
  elif [ "$top_rc" -eq 1 ]; then
    say_fail "kubectl top pods -n $NS still reports a pod at or above 40Mi memory; stop the runaway Deployment and wait ~15s for metrics-server to refresh"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the runaway phoenix-cache Deployment is out of service, the three healthy caches stayed running untouched, metrics-server is intact, and all remaining pods in $NS sit below 40Mi"

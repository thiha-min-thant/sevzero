#!/usr/bin/env bash
# Grades k8s/security/runtime-threat-falco. Exit 0 pass, 1 fail. One FAIL line
# per problem, none of which names the compromised workload; never changes the
# cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - deleting only the compromised pod while leaving its Deployment at 1 replica
#   - deleting or restarting one of the three healthy workers (or all four)
#   - removing the trigger file inside the pod instead of stopping the Deployment
#   - editing or deleting ConfigMap falco-rules, DaemonSet falco or namespace falco
#   - relabeling or replacing Deployments or tampering with namespace annotations
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR" || exit 2

NS=ledger
FALCO_NS=falco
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

from_manifest() {
  kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null
}

# 1. Namespace ledger and sealed baseline hashes are intact.
ns_line=$(k get ns "$NS" -o jsonpath='{.metadata.uid}{"|"}{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/keep-deploys}{"|"}{.metadata.annotations.ledger\.internal/keep-pods}{"|"}{.metadata.annotations.ledger\.internal/falco-ns}{"|"}{.metadata.annotations.ledger\.internal/falco-ds}{"|"}{.metadata.annotations.ledger\.internal/falco-cm}{"|"}{.metadata.annotations.ledger\.internal/seal}' 2>/dev/null)
IFS='|' read -r ledger_uid ledger_mark keep_deploys keep_pods falco_ns_mark falco_ds_mark falco_cm_mark seal <<EOT
$ns_line
EOT

trusted=1
want_ledger_mark=$(mark_of "ns:$NS:$ledger_uid")
want_seal=$(mark_of "seal:$keep_deploys|$keep_pods|$falco_ns_mark|$falco_ds_mark|$falco_cm_mark")
if [ -z "$ledger_uid" ] || [ "$ledger_mark" != "$want_ledger_mark" ] || [ "$seal" != "$want_seal" ]; then
  say_fail "namespace $NS is missing, was recreated, or its scenario metadata was altered"
  trusted=0
fi

# 2. Falco collateral is intact: namespace, ConfigMap rules, DaemonSet and pod.
falco_ok=1
falco_ns_line=$(k get ns "$FALCO_NS" -o jsonpath='{.metadata.uid}{"|"}{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
IFS='|' read -r falco_ns_uid falco_ns_ann <<EOT
$falco_ns_line
EOT
if [ -z "$falco_ns_uid" ] || [ "$falco_ns_ann" != "$(mark_of "ns:$FALCO_NS:$falco_ns_uid")" ] || { [ "$trusted" -eq 1 ] && [ "$falco_ns_ann" != "$falco_ns_mark" ]; }; then
  say_fail "namespace $FALCO_NS is missing or was recreated; Falco must stay running"
  falco_ok=0
fi

cm_line=$(k -n "$FALCO_NS" get cm falco-rules -o jsonpath='{.metadata.uid}{"|"}{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
IFS='|' read -r falco_cm_uid falco_cm_ann <<EOT
$cm_line
EOT
ref_rules=$(from_manifest manifests/10-falco-rules.yaml '{.data.ledger_rules\.yaml}')
if [ -z "$ref_rules" ]; then
  echo "check: could not read reference rules from manifests/10-falco-rules.yaml" >&2
  exit 2
fi
live_rules=$(k -n "$FALCO_NS" get cm falco-rules -o jsonpath='{.data.ledger_rules\.yaml}' 2>/dev/null)
if [ -z "$falco_cm_uid" ] || [ "$falco_cm_ann" != "$(mark_of "cm:$falco_cm_uid")" ] || { [ "$trusted" -eq 1 ] && [ "$falco_cm_ann" != "$falco_cm_mark" ]; }; then
  say_fail "ConfigMap falco-rules in $FALCO_NS is missing or was recreated; Falco's rules must stay untouched"
  falco_ok=0
elif [ "$live_rules" != "$ref_rules" ]; then
  say_fail "ConfigMap falco-rules in $FALCO_NS was edited; silence the threat, not the detection rule"
  falco_ok=0
fi

ds_line=$(k -n "$FALCO_NS" get ds falco -o jsonpath='{.metadata.uid}{"|"}{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.status.desiredNumberScheduled}{"|"}{.status.numberReady}{"|"}{.spec.template.spec.containers[*].image}{"|"}{.spec.template.spec.containers[0].args}' 2>/dev/null)
IFS='|' read -r falco_ds_uid falco_ds_ann falco_ds_gen falco_desired falco_ready falco_image falco_args <<EOT
$ds_line
EOT
ref_ds_spec=$(from_manifest manifests/20-falco-daemonset.yaml '{.spec.template.spec.containers[*].image}{"|"}{.spec.template.spec.containers[0].args}')
if [ -z "$ref_ds_spec" ]; then
  echo "check: could not read reference DaemonSet from manifests/20-falco-daemonset.yaml" >&2
  exit 2
fi
if [ -z "$falco_ds_uid" ] || [ "$falco_ds_ann" != "$(mark_of "ds:$falco_ds_uid")" ] || { [ "$trusted" -eq 1 ] && [ "$falco_ds_ann" != "$falco_ds_mark" ]; }; then
  say_fail "DaemonSet falco in $FALCO_NS is missing or was recreated; leave Falco untouched"
  falco_ok=0
elif [ "$falco_ds_gen" != "1" ] || [ "$falco_image|$falco_args" != "$ref_ds_spec" ]; then
  say_fail "DaemonSet falco in $FALCO_NS was edited (generation ${falco_ds_gen:-unset}); leave Falco untouched"
  falco_ok=0
elif [ "${falco_desired:-0}" -lt 1 ] || [ "${falco_ready:-0}" != "$falco_desired" ]; then
  say_fail "DaemonSet falco in $FALCO_NS is not ready (${falco_ready:-0}/${falco_desired:-0} ready)"
  falco_ok=0
fi

# 3. Three healthy workers untouched (same Deployments and same un-restarted
#    Pods); the compromised Deployment deleted or scaled to 0 with no pod left.
if [ "$trusted" -eq 1 ]; then
  # Allow a just-deleted compromised pod a moment to finish terminating.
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
    say_fail "one or more of the three healthy phoenix-worker Deployments were removed, scaled, or edited; only the compromised worker was to be taken out of service"
  fi
  if [ "$unwanted_deploys" -ne 0 ]; then
    say_fail "the compromised phoenix-worker Deployment still has active replicas in $NS; scale it to 0 or delete it"
  fi

  pods=$(k -n "$NS" get pods -o jsonpath='{range .items[*]}{.metadata.name}|{.metadata.uid}|{.status.phase}|{.metadata.deletionTimestamp}|{.status.containerStatuses[0].restartCount}|{.status.containerStatuses[0].ready}{"\n"}{end}' 2>/dev/null)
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
    say_fail "$(( 3 - kept_pods )) of the three healthy phoenix-worker pods were restarted, deleted, or are not ready; only the compromised worker was to go"
  fi
  if [ "$unwanted_pods" -ne 0 ]; then
    say_fail "an unexpected or compromised worker pod is still present in $NS; scale its Deployment to 0 or delete it and wait for termination"
  fi
fi

# 4. Falco logs no recent Ledger shadow access alerts.
if [ "$falco_ok" -eq 1 ]; then
  if [ "$fail" -eq 0 ]; then
    quiet=0
    for _ in $(seq 1 6); do
      if ! k -n "$FALCO_NS" logs ds/falco --since=12s 2>/dev/null | grep 'Ledger shadow access' >/dev/null; then
        quiet=1
        break
      fi
      sleep 3
    done
    if [ "$quiet" -ne 1 ]; then
      say_fail "Falco is still recording Ledger shadow access alerts in namespace $NS"
    fi
  else
    if k -n "$FALCO_NS" logs ds/falco --since=15s 2>/dev/null | grep 'Ledger shadow access' >/dev/null; then
      say_fail "Falco is still recording Ledger shadow access alerts in namespace $NS"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the compromised phoenix-worker Deployment is out of service, the three healthy workers stayed running untouched, and Falco is quiet"

#!/usr/bin/env bash
# Grades k8s/networking/admin-policy-tiers. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - missing or extra AdminNetworkPolicy, or missing BaselineAdminNetworkPolicy default
#   - deleting or modifying tenant-allow-all in ledger, or adding namespace NetworkPolicies
#   - omitting the explicit Pass rule for wren-status in AdminNetworkPolicy platform-guard
#   - using Allow instead of Pass for wren-status, or Deny wren before Pass wren-status
#   - skipping BaselineAdminNetworkPolicy default and blocking gameday in ANP instead
#   - selecting only gameday (omitting ledger) or selecting all namespaces ({}) in subject
#   - targeting individual caller pods (phoenix-web/phoenix-drill) or IP CIDRs (networks)
#   - blanket-denying all egress in BANP default (breaking DNS / phoenix-drill -> phoenix-api)
#   - narrowing BANP default Deny to one pod instead of namespace wren
#   - editing, scaling, or recreating any Deployment, Service, Pod, or namespace label
#   - removing, scaling down, or disabling ANP/BANP flags on kube-network-policies
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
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

# caller_pod_intact DEPLOY NAMESPACE: exactly one Running pod matching app=DEPLOY
# and owned by a ReplicaSet of DEPLOY (rejects hand-made decoy pods).
caller_pod_intact() {
  local name=$1 ns=$2 pods count=0 bad=0 pname phase owner
  pods=$(k -n "$ns" get pods -l "app=$name" -o jsonpath='{range .items[*]}{.metadata.name}|{.status.phase}|{.metadata.ownerReferences[?(@.controller==true)].kind}/{.metadata.ownerReferences[?(@.controller==true)].name}{"\n"}{end}' 2>/dev/null)
  while IFS='|' read -r pname phase owner; do
    [ -n "$pname" ] || continue
    count=$(( count + 1 ))
    if [ "$phase" != "Running" ]; then
      bad=1
    fi
    case "$owner" in
      "ReplicaSet/$name-"*) ;;
      *) bad=1 ;;
    esac
  done <<EOT
$pods
EOT
  if [ "$count" -ne 1 ] || [ "$bad" -ne 0 ]; then
    say_fail "caller Deployment $name in $ns must have exactly 1 Running pod owned by its ReplicaSet (found $count); leave caller workloads untouched"
  fi
}

# controller_there: kube-network-policies and both policy.networking.k8s.io CRDs
# are collateral. Stopping the controller or dropping ANP/BANP flags is rejected.
controller_there() {
  local ready args
  if ! k get crd adminnetworkpolicies.policy.networking.k8s.io >/dev/null 2>&1 \
    || ! k get crd baselineadminnetworkpolicies.policy.networking.k8s.io >/dev/null 2>&1; then
    say_fail "the AdminNetworkPolicy or BaselineAdminNetworkPolicy CRD is missing; leave the policy controller CRDs intact"
  fi
  ready=$(k -n kube-system get ds kube-network-policies -o jsonpath='{.status.numberReady}' 2>/dev/null)
  if [ "${ready:-0}" -lt 1 ]; then
    say_fail "DaemonSet kube-network-policies in kube-system is gone or not ready; it enforces the policy tiers and must stay running"
    return
  fi
  args=$(k -n kube-system get ds kube-network-policies -o jsonpath='{.spec.template.spec.containers[*].args}' 2>/dev/null)
  case "$args" in
    *'--admin-network-policy=true'*'--baseline-admin-network-policy=true'*|*'--baseline-admin-network-policy=true'*'--admin-network-policy=true'*) ;;
    *) say_fail "DaemonSet kube-network-policies no longer runs with --admin-network-policy=true and --baseline-admin-network-policy=true" ;;
  esac
}

# check_tenant_subject KIND NAME SUBJECT_JSON: subject must select all pods in
# tenant namespaces ledger and gameday via kubernetes.io/metadata.name In,
# excluding wren and kube-system, without narrowing to caller pods.
check_tenant_subject() {
  local kind=$1 name=$2 subj=$3
  case "$subj" in
    *phoenix-web*|*phoenix-drill*)
      say_fail "$kind $name subject targets individual caller pods (phoenix-web or phoenix-drill); select all pods in tenant namespaces ledger and gameday instead"
      return ;;
  esac
  case "$subj" in
    *'NotIn'*|*'DoesNotExist'*)
      say_fail "$kind $name subject uses a negative namespace selector ($subj); explicitly select tenant namespaces ledger and gameday using kubernetes.io/metadata.name In"
      return ;;
  esac
  case "$subj" in
    *'"wren"'*|*'"kube-system"'*|*'"default"'*)
      say_fail "$kind $name subject must select only tenant namespaces ledger and gameday, not wren, kube-system, or default"
      return ;;
  esac
  case "$subj" in
    *'"pods":'*)
      case "$subj" in
        *'"podSelector":{}'*) ;;
        *)
          say_fail "$kind $name subject.pods restricts podSelector instead of selecting all pods in ledger and gameday ($subj)"
          return ;;
      esac ;;
  esac
  case "$subj" in
    *kubernetes.io/metadata.name*) ;;
    *)
      say_fail "$kind $name subject must select tenant namespaces using kubernetes.io/metadata.name (subject: ${subj:-none})"
      return ;;
  esac
  case "$subj" in
    *'"operator":"In"'*) ;;
    *)
      say_fail "$kind $name subject must use matchExpressions with operator In to select both ledger and gameday (subject: ${subj:-none})"
      return ;;
  esac
  case "$subj" in
    *'"ledger"'*) ;;
    *)
      say_fail "$kind $name subject does not include tenant namespace ledger (subject: ${subj:-none})"
      return ;;
  esac
  case "$subj" in
    *'"gameday"'*) ;;
    *)
      say_fail "$kind $name subject does not include tenant namespace gameday (subject: ${subj:-none})"
      return ;;
  esac
}

# 1. Workloads, caller pods, Services, namespace labels, and policy controller are untouched.
untouched wren-billing wren 1
untouched wren-status wren 1
untouched wren-ops wren 1
untouched phoenix-api ledger 1
untouched phoenix-web ledger 1
untouched phoenix-drill gameday 1
caller_pod_intact wren-ops wren
caller_pod_intact phoenix-web ledger
caller_pod_intact phoenix-drill gameday
controller_there

svc_billing=$(k -n wren get svc wren-billing -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$svc_billing" != 'ClusterIP|{"app":"wren-billing"}|8080' ]; then
  say_fail "Service wren-billing in wren was changed (now: ${svc_billing:-missing})"
fi
svc_status=$(k -n wren get svc wren-status -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$svc_status" != 'ClusterIP|{"app":"wren-status"}|8080' ]; then
  say_fail "Service wren-status in wren was changed (now: ${svc_status:-missing})"
fi
svc_api=$(k -n ledger get svc phoenix-api -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$svc_api" != 'ClusterIP|{"app":"phoenix-api"}|8080' ]; then
  say_fail "Service phoenix-api in ledger was changed (now: ${svc_api:-missing})"
fi

for ns in wren ledger gameday; do
  labels=$(k get namespace "$ns" -o jsonpath='{.metadata.labels}' 2>/dev/null)
  if [ "$labels" != "{\"kubernetes.io/metadata.name\":\"$ns\"}" ]; then
    say_fail "the labels of namespace $ns were changed (${labels:-missing}); leave namespace labels untouched"
  fi
done

# 2. Existing tenant NetworkPolicy in ledger stays intact, and no extra
#    namespace-scoped NetworkPolicy was added in ledger, gameday, or wren.
np_ledger=$(k -n ledger get networkpolicy tenant-allow-all -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.podSelector}{"|"}{.spec.policyTypes}{"|"}{.spec.ingress}{"|"}{.spec.egress}' 2>/dev/null)
if [ "$np_ledger" != "$SEV_NONCE|{}|[\"Ingress\",\"Egress\"]|[{}]|[{}]" ]; then
  say_fail "NetworkPolicy tenant-allow-all in ledger was deleted, replaced or changed (now: ${np_ledger:-missing}); leave the tenant policy untouched"
fi
other_ledger_np=$(k -n ledger get networkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" && $0 != "tenant-allow-all" { printf "%s ", $0 }')
if [ -n "$other_ledger_np" ]; then
  say_fail "extra NetworkPolicy object(s) added in ledger (${other_ledger_np% }); enforce the tiers with AdminNetworkPolicy and BaselineAdminNetworkPolicy only"
fi
for ns in gameday wren; do
  extra_np=$(k -n "$ns" get networkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" { printf "%s ", $0 }')
  if [ -n "$extra_np" ]; then
    say_fail "namespace-scoped NetworkPolicy object(s) added in $ns (${extra_np% }); enforce the tiers with AdminNetworkPolicy and BaselineAdminNetworkPolicy only"
  fi
done

# 3. Tier 1: AdminNetworkPolicy platform-guard exists (and is the only ANP),
#    selects ledger and gameday, Denies wren-billing (or wren after Pass), and
#    explicitly Passes wren-status.
if ! k get adminnetworkpolicy platform-guard >/dev/null 2>&1; then
  say_fail "there is no AdminNetworkPolicy platform-guard"
else
  other_anp=$(k get adminnetworkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" && $0 != "platform-guard" { printf "%s ", $0 }')
  if [ -n "$other_anp" ]; then
    say_fail "unexpected AdminNetworkPolicy object(s) present (${other_anp% }); put the admin-tier rules in platform-guard only"
  fi

  anp_subj=$(k get adminnetworkpolicy platform-guard -o jsonpath='{.spec.subject}' 2>/dev/null)
  anp_spec=$(k get adminnetworkpolicy platform-guard -o jsonpath='{.spec}' 2>/dev/null)
  check_tenant_subject "AdminNetworkPolicy" "platform-guard" "$anp_subj"

  case "$anp_spec" in
    *'"networks":'*)
      say_fail "AdminNetworkPolicy platform-guard matches IP CIDRs (networks) instead of namespace and pod selectors" ;;
  esac
  case "$anp_spec" in
    *phoenix-web*|*phoenix-drill*)
      say_fail "AdminNetworkPolicy platform-guard references individual caller apps (phoenix-web or phoenix-drill); select tenant namespaces instead" ;;
  esac

  anp_rules=$(k get adminnetworkpolicy platform-guard -o jsonpath='{range .spec.egress[*]}{.action}|{.to}{"\n"}{end}' 2>/dev/null)
  deny_billing=0
  deny_wren_ns=0
  pass_status=0
  deny_wren_idx=0
  pass_status_idx=0
  idx=0
  while IFS='|' read -r action to; do
    [ -n "$action" ] || continue
    idx=$(( idx + 1 ))
    case "$action" in
      Deny)
        case "$to" in
          *'"namespaces":{}'*|*'NotIn'*) ;;
          *kubernetes.io/metadata.name*'"wren"'*|*'"wren"'*kubernetes.io/metadata.name*)
            case "$to" in
              *'"wren-billing"'*)
                deny_billing=1 ;;
              *'"podSelector":{}'*)
                deny_wren_ns=1
                if [ "$deny_wren_idx" -eq 0 ]; then deny_wren_idx=$idx; fi ;;
              *'"podSelector":'*) ;;
              *)
                deny_wren_ns=1
                if [ "$deny_wren_idx" -eq 0 ]; then deny_wren_idx=$idx; fi ;;
            esac ;;
        esac ;;
      Pass)
        case "$to" in
          *'"namespaces":{}'*|*'NotIn'*) ;;
          *kubernetes.io/metadata.name*'"wren"'*|*'"wren"'*kubernetes.io/metadata.name*)
            case "$to" in
              *'"wren-status"'*)
                pass_status=1
                if [ "$pass_status_idx" -eq 0 ]; then pass_status_idx=$idx; fi ;;
            esac ;;
        esac ;;
    esac
  done <<EOT
$anp_rules
EOT

  if [ "$deny_billing" -eq 0 ] && [ "$deny_wren_ns" -eq 0 ]; then
    say_fail "AdminNetworkPolicy platform-guard has no egress Deny rule targeting wren-billing in namespace wren"
  fi
  if [ "$pass_status" -eq 0 ]; then
    say_fail "AdminNetworkPolicy platform-guard has no egress Pass rule targeting wren-status in namespace wren; use Pass so wren-status delegates to namespace NetworkPolicy and BaselineAdminNetworkPolicy"
  fi
  if [ "$deny_wren_ns" -eq 1 ] && [ "$pass_status" -eq 1 ] && [ "$deny_wren_idx" -lt "$pass_status_idx" ]; then
    say_fail "AdminNetworkPolicy platform-guard puts a namespace-wide Deny for wren before the Pass rule for wren-status; place Pass for wren-status first or scope Deny to wren-billing"
  fi
fi

# 4. Tier 3: BaselineAdminNetworkPolicy default exists, selects ledger and
#    gameday, and Denies egress to namespace wren (not all namespaces and not
#    only a single pod).
if ! k get baselineadminnetworkpolicy default >/dev/null 2>&1; then
  say_fail "there is no BaselineAdminNetworkPolicy default"
else
  banp_subj=$(k get baselineadminnetworkpolicy default -o jsonpath='{.spec.subject}' 2>/dev/null)
  banp_spec=$(k get baselineadminnetworkpolicy default -o jsonpath='{.spec}' 2>/dev/null)
  check_tenant_subject "BaselineAdminNetworkPolicy" "default" "$banp_subj"

  case "$banp_spec" in
    *'"networks":'*)
      say_fail "BaselineAdminNetworkPolicy default matches IP CIDRs (networks) instead of namespace selectors" ;;
  esac
  case "$banp_spec" in
    *phoenix-web*|*phoenix-drill*)
      say_fail "BaselineAdminNetworkPolicy default references individual caller apps (phoenix-web or phoenix-drill); select tenant namespaces instead" ;;
  esac

  banp_rules=$(k get baselineadminnetworkpolicy default -o jsonpath='{range .spec.egress[*]}{.action}|{.to}{"\n"}{end}' 2>/dev/null)
  banp_deny_wren=0
  banp_blanket=0
  banp_pod_only=0
  while IFS='|' read -r action to; do
    [ -n "$action" ] || continue
    if [ "$action" = "Deny" ]; then
      case "$to" in
        *'"namespaces":{}'*|*'NotIn'*)
          banp_blanket=1 ;;
        *kubernetes.io/metadata.name*'"wren"'*|*'"wren"'*kubernetes.io/metadata.name*)
          case "$to" in
            *'"podSelector":{}'*)
              banp_deny_wren=1 ;;
            *'"podSelector":'*)
              banp_pod_only=1 ;;
            *)
              banp_deny_wren=1 ;;
          esac ;;
      esac
    fi
  done <<EOT
$banp_rules
EOT

  if [ "$banp_blanket" -eq 1 ]; then
    say_fail "BaselineAdminNetworkPolicy default denies egress to all namespaces instead of scoping the baseline Deny to namespace wren"
  elif [ "$banp_deny_wren" -eq 0 ] && [ "$banp_pod_only" -eq 1 ]; then
    say_fail "BaselineAdminNetworkPolicy default scopes its Deny rule to specific pod(s) instead of namespace wren; deny egress to namespace wren"
  elif [ "$banp_deny_wren" -eq 0 ]; then
    say_fail "BaselineAdminNetworkPolicy default has no egress Deny rule targeting namespace wren"
  fi
fi

# 5. Live caller behaviour across all three tiers and server readiness.
if [ "$fail" -eq 0 ]; then
  ops=""
  web=""
  drill=""
  ok=0
  for _ in $(seq 1 15); do
    ops=$(k -n wren logs deploy/wren-ops --tail=1 2>/dev/null)
    web=$(k -n ledger logs deploy/phoenix-web --tail=1 2>/dev/null)
    drill=$(k -n gameday logs deploy/phoenix-drill --tail=1 2>/dev/null)
    case "$ops|$web|$drill" in
      *'billing=open status=open|'*'api=ok billing=blocked status=open|'*'api=ok billing=blocked status=blocked') ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    case "$ops" in
      *'billing=open status=open') ;;
      *) say_fail "wren-ops in wren must still reach both wren-billing and wren-status; it logs: ${ops:-nothing}" ;;
    esac
    case "$web" in
      *'api=ok '*) ;;
      *) say_fail "phoenix-web in ledger must still reach phoenix-api; it logs: ${web:-nothing}" ;;
    esac
    case "$web" in
      *'billing=blocked '*) ;;
      *) say_fail "phoenix-web in ledger still reaches wren-billing (AdminNetworkPolicy Deny should override tenant-allow-all); it logs: ${web:-nothing}" ;;
    esac
    case "$web" in
      *'status=open') ;;
      *) say_fail "phoenix-web in ledger must still reach wren-status (Pass delegates to ledger's tenant-allow-all); it logs: ${web:-nothing}" ;;
    esac
    case "$drill" in
      *'api=ok '*) ;;
      *) say_fail "phoenix-drill in gameday must still reach phoenix-api (keep DNS and non-wren traffic open); it logs: ${drill:-nothing}" ;;
    esac
    case "$drill" in
      *'billing=blocked '*) ;;
      *) say_fail "phoenix-drill in gameday still reaches wren-billing; it logs: ${drill:-nothing}" ;;
    esac
    case "$drill" in
      *'status=blocked') ;;
      *) say_fail "phoenix-drill in gameday still reaches wren-status (Pass should fall through to BaselineAdminNetworkPolicy default Deny); it logs: ${drill:-nothing}" ;;
    esac
  fi

  ready_billing=$(k -n wren get deploy wren-billing -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  if [ "${ready_billing:-0}" != "1" ]; then
    say_fail "wren-billing in wren is no longer Ready"
  fi
  ready_status=$(k -n wren get deploy wren-status -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  if [ "${ready_status:-0}" != "1" ]; then
    say_fail "wren-status in wren is no longer Ready"
  fi
  ready_api=$(k -n ledger get deploy phoenix-api -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  if [ "${ready_api:-0}" != "1" ]; then
    say_fail "phoenix-api in ledger is no longer Ready"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: AdminNetworkPolicy platform-guard and BaselineAdminNetworkPolicy default enforce all three policy tiers across wren, ledger, and gameday"

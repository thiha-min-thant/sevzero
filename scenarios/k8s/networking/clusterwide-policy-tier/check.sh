#!/usr/bin/env bash
# Grades k8s/networking/clusterwide-policy-tier. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - deleting or modifying tenant-allow-all in ledger or gameday
#   - adding a namespace-scoped NetworkPolicy or CiliumNetworkPolicy
#   - an allow-only CiliumClusterwideNetworkPolicy without ingressDeny/egressDeny
#   - blocking individual caller apps (phoenix-web/phoenix-drill) or CIDRs
#   - blocking wren-ops from wren-control, or breaking phoenix-web -> phoenix-api
#   - blocking kubelet readiness probes on wren-control or phoenix-api
#   - editing, scaling, or recreating any Deployment, Service, or namespace label
#   - removing or stopping Cilium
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

# cilium_there: the CNI is collateral. Removing or stopping Cilium is not a
# way to solve anything here.
cilium_there() {
  local ready
  ready=$(k -n kube-system get ds cilium -o jsonpath='{.status.numberReady}' 2>/dev/null)
  if [ "${ready:-0}" -lt 1 ]; then
    say_fail "the Cilium agent (DaemonSet cilium in kube-system) is gone or not ready; it is the cluster's network and has to stay"
  fi
}

has_ns_key() {
  case "$1" in
    *io.kubernetes.pod.namespace*|*io.cilium.k8s.namespace.labels.kubernetes.io/metadata.name*) return 0 ;;
    *) return 1 ;;
  esac
}

has_wren_control() {
  case "$1" in
    *'"wren-control"'*)
      case "$1" in
        *'"wren"'*) has_ns_key "$1"; return $? ;;
      esac ;;
  esac
  return 1
}

# 1. Workloads, Services, namespace labels, and Cilium are untouched.
untouched wren-control wren 1
untouched wren-ops wren 1
untouched phoenix-api ledger 1
untouched phoenix-web ledger 1
untouched phoenix-drill gameday 1
cilium_there

svc_wren=$(k -n wren get svc wren-control -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$svc_wren" != 'ClusterIP|{"app":"wren-control"}|8080' ]; then
  say_fail "Service wren-control in wren was changed (now: ${svc_wren:-missing})"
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

# 2. Tenant allow-all NetworkPolicies stay intact, and no namespace-scoped
#    NetworkPolicy or CiliumNetworkPolicy was added.
for tns in ledger gameday; do
  np=$(k -n "$tns" get networkpolicy tenant-allow-all -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.podSelector}{"|"}{.spec.policyTypes}{"|"}{.spec.ingress}{"|"}{.spec.egress}' 2>/dev/null)
  if [ "$np" != "$SEV_NONCE|{}|[\"Ingress\",\"Egress\"]|[{}]|[{}]" ]; then
    say_fail "NetworkPolicy tenant-allow-all in $tns was deleted, replaced or changed (now: ${np:-missing}); leave the tenant policies untouched"
  fi
  other_np=$(k -n "$tns" get networkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" && $0 != "tenant-allow-all" { printf "%s ", $0 }')
  if [ -n "$other_np" ]; then
    say_fail "extra NetworkPolicy object(s) added in $tns (${other_np% }); enforce the rule with CiliumClusterwideNetworkPolicy only"
  fi
  other_cnp=$(k -n "$tns" get ciliumnetworkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" { printf "%s ", $0 }')
  if [ -n "$other_cnp" ]; then
    say_fail "namespace-scoped CiliumNetworkPolicy object(s) added in $tns (${other_cnp% }); enforce the rule with CiliumClusterwideNetworkPolicy only"
  fi
done

wren_np=$(k -n wren get networkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" { printf "%s ", $0 }')
if [ -n "$wren_np" ]; then
  say_fail "namespace-scoped NetworkPolicy object(s) added in wren (${wren_np% }); enforce the rule with CiliumClusterwideNetworkPolicy only"
fi
wren_cnp=$(k -n wren get ciliumnetworkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" { printf "%s ", $0 }')
if [ -n "$wren_cnp" ]; then
  say_fail "namespace-scoped CiliumNetworkPolicy object(s) added in wren (${wren_cnp% }); enforce the rule with CiliumClusterwideNetworkPolicy only"
fi

# 3. The cluster-wide deny policy wren-control-deny exists and uses explicit
#    deny rules (ingressDeny or egressDeny) targeting wren-control and tenant
#    namespaces, not individual caller apps or CIDRs.
if ! k get ciliumclusterwidenetworkpolicy wren-control-deny >/dev/null 2>&1; then
  say_fail "there is no CiliumClusterwideNetworkPolicy wren-control-deny"
else
  other_ccnp=$(k get ciliumclusterwidenetworkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" && $0 != "wren-control-deny" { printf "%s ", $0 }')
  if [ -n "$other_ccnp" ]; then
    say_fail "unexpected CiliumClusterwideNetworkPolicy object(s) present (${other_ccnp% }); put the policy in wren-control-deny only"
  fi

  ingress_deny=$(k get ciliumclusterwidenetworkpolicy wren-control-deny -o jsonpath='{.spec.ingressDeny}{.specs[*].ingressDeny}' 2>/dev/null)
  egress_deny=$(k get ciliumclusterwidenetworkpolicy wren-control-deny -o jsonpath='{.spec.egressDeny}{.specs[*].egressDeny}' 2>/dev/null)
  selectors=$(k get ciliumclusterwidenetworkpolicy wren-control-deny -o jsonpath='{.spec.endpointSelector}{.specs[*].endpointSelector}' 2>/dev/null)
  spec_all=$(k get ciliumclusterwidenetworkpolicy wren-control-deny -o jsonpath='{.spec}{.specs}' 2>/dev/null)

  has_ingress_deny=0
  case "$ingress_deny" in *'{'*) has_ingress_deny=1 ;; esac
  has_egress_deny=0
  case "$egress_deny" in *'{'*) has_egress_deny=1 ;; esac

  if [ "$has_ingress_deny" -eq 0 ] && [ "$has_egress_deny" -eq 0 ]; then
    say_fail "CiliumClusterwideNetworkPolicy wren-control-deny has no ingressDeny or egressDeny rule; use Cilium's explicit deny rules so cluster-wide policy overrides tenant allow-all policies"
  else
    case "$spec_all" in
      *phoenix-web*|*phoenix-drill*)
        say_fail "CiliumClusterwideNetworkPolicy wren-control-deny targets individual caller apps (phoenix-web or phoenix-drill); block all pods of namespaces ledger and gameday instead" ;;
    esac
    case "$spec_all" in
      *fromCIDR*|*toCIDR*)
        say_fail "CiliumClusterwideNetworkPolicy wren-control-deny matches IP CIDRs instead of Kubernetes endpoints; select endpoints by namespace and pod labels" ;;
    esac

    if [ "$has_ingress_deny" -eq 1 ] && [ "$has_egress_deny" -eq 0 ]; then
      if ! has_wren_control "$selectors"; then
        say_fail "CiliumClusterwideNetworkPolicy wren-control-deny uses ingressDeny, so its endpointSelector must select app=wren-control in namespace wren (endpointSelector: ${selectors:-none})"
      fi
      if ! has_ns_key "$ingress_deny"; then
        say_fail "CiliumClusterwideNetworkPolicy wren-control-deny ingressDeny must match tenant pods by namespace label (io.kubernetes.pod.namespace)"
      fi
    elif [ "$has_egress_deny" -eq 1 ] && [ "$has_ingress_deny" -eq 0 ]; then
      if ! has_ns_key "$selectors"; then
        say_fail "CiliumClusterwideNetworkPolicy wren-control-deny uses egressDeny, so its endpointSelector must select tenant pods by namespace label (io.kubernetes.pod.namespace)"
      fi
      if ! has_wren_control "$egress_deny"; then
        say_fail "CiliumClusterwideNetworkPolicy wren-control-deny egressDeny must target app=wren-control in namespace wren (egressDeny: ${egress_deny:-none})"
      fi
    else
      if ! has_wren_control "$spec_all"; then
        say_fail "CiliumClusterwideNetworkPolicy wren-control-deny must target app=wren-control in namespace wren"
      fi
    fi
  fi
fi

# 4. Live caller behaviour across namespaces and server readiness.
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
      *'control=open|'*'api=ok control=blocked|'*'control=blocked') ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    case "$ops" in
      *'control=open') ;;
      *) say_fail "wren-ops in wren must still reach wren-control; it logs: ${ops:-nothing}" ;;
    esac
    case "$web" in
      *'api=ok '*) ;;
      *) say_fail "phoenix-web in ledger must still reach phoenix-api; it logs: ${web:-nothing}" ;;
    esac
    case "$web" in
      *'control=blocked') ;;
      *) say_fail "phoenix-web in ledger still reaches wren-control; it logs: ${web:-nothing}" ;;
    esac
    case "$drill" in
      *'control=blocked') ;;
      *) say_fail "phoenix-drill in gameday still reaches wren-control; it logs: ${drill:-nothing}" ;;
    esac
  fi

  ready_wren=$(k -n wren get deploy wren-control -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  if [ "${ready_wren:-0}" != "1" ]; then
    say_fail "wren-control in wren is no longer Ready; the policy also stopped the kubelet's readiness probe"
  fi
  ready_api=$(k -n ledger get deploy phoenix-api -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  if [ "${ready_api:-0}" != "1" ]; then
    say_fail "phoenix-api in ledger is no longer Ready"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: CiliumClusterwideNetworkPolicy wren-control-deny blocks ledger and gameday from wren-control despite tenant-allow-all, while wren-ops and phoenix-web->phoenix-api keep working"

#!/usr/bin/env bash
# Grades k8s/networking/pod-cidr-split. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - using podSelector or namespaceSelector instead of ipBlock
#   - allowing 0.0.0.0/0 instead of the cluster's 10.250.0.0/16 pod subnet
#   - allowing only worker1's /24 without using the cluster /16 + except
#   - excluding only phoenix-web-b's /32 pod IP instead of worker2's /24 PodCIDR
#   - adding a second NetworkPolicy or CiliumNetworkPolicy / CCNP
#   - blocking kubelet readiness probes on phoenix-archive
#   - editing, scaling, or recreating any Deployment or Service
#   - removing or stopping Cilium
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
NS=ledger
POD_SUBNET="10.250.0.0/16"
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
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

cilium_there() {
  local line ready desired
  line=$(k -n kube-system get ds cilium -o jsonpath='{.status.numberReady}{"|"}{.status.desiredNumberScheduled}' 2>/dev/null)
  IFS='|' read -r ready desired <<EOT
$line
EOT
  if [ "${ready:-0}" -lt 3 ] || [ "${ready:-0}" != "${desired:-0}" ]; then
    say_fail "the Cilium agent (DaemonSet cilium in kube-system) has ${ready:-0} of ${desired:-0} pods ready; it must stay running on all nodes"
  fi
}

# 1. Workloads, Service, and Cilium are untouched.
untouched phoenix-archive "$NS" 1
untouched phoenix-web-a "$NS" 1
untouched phoenix-web-b "$NS" 1
cilium_there

svc=$(k -n "$NS" get svc phoenix-archive -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$svc" != 'ClusterIP|{"app":"phoenix-archive"}|8080' ]; then
  say_fail "Service phoenix-archive in $NS was changed (now: ${svc:-missing})"
fi

# 2. Identify the quarantined -worker2 node and its /24 PodCIDR and confirm
#    against setup's hash on the namespace.
worker2_line=$(k get nodes -o jsonpath='{range .items[*]}{.metadata.name}|{.spec.podCIDR}{"\n"}{end}' 2>/dev/null | awk -F'|' '$1 ~ /-worker2$/ { print; exit }')
IFS='|' read -r worker2 worker2_cidr <<EOT
$worker2_line
EOT
recorded_hash=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/quarantined}' 2>/dev/null)
if [ -z "$worker2" ] || [ -z "$worker2_cidr" ]; then
  say_fail "could not find the -worker2 node and its spec.podCIDR"
elif [ "$(sha256_of "$SEV_NONCE:$worker2:$worker2_cidr")" != "$recorded_hash" ]; then
  say_fail "namespace $NS annotation or -worker2 PodCIDR does not match the cluster setup"
fi

# 3. Only NetworkPolicy archive-cidr in ledger; no extra NetworkPolicy,
#    CiliumNetworkPolicy, or CiliumClusterwideNetworkPolicy.
other_np=$(k -n "$NS" get networkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" && $0 != "archive-cidr" { printf "%s ", $0 }')
if [ -n "$other_np" ]; then
  say_fail "extra NetworkPolicy object(s) present in $NS (${other_np% }); put the rule in archive-cidr only"
fi
cnp=$(k -n "$NS" get ciliumnetworkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" { printf "%s ", $0 }')
if [ -n "$cnp" ]; then
  say_fail "CiliumNetworkPolicy object(s) present in $NS (${cnp% }); use Kubernetes NetworkPolicy archive-cidr"
fi
ccnp=$(k get ciliumclusterwidenetworkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" { printf "%s ", $0 }')
if [ -n "$ccnp" ]; then
  say_fail "CiliumClusterwideNetworkPolicy object(s) present (${ccnp% }); use Kubernetes NetworkPolicy archive-cidr"
fi

# 4. NetworkPolicy archive-cidr spec: selects phoenix-archive, Ingress,
#    TCP 8080, ipBlock cidr=10.250.0.0/16 with except containing worker2's /24,
#    and no podSelector/namespaceSelector in from.
if ! k -n "$NS" get networkpolicy archive-cidr >/dev/null 2>&1; then
  say_fail "there is no NetworkPolicy archive-cidr in $NS"
else
  sel=$(k -n "$NS" get networkpolicy archive-cidr -o jsonpath='{.spec.podSelector}' 2>/dev/null)
  types=$(k -n "$NS" get networkpolicy archive-cidr -o jsonpath='{.spec.policyTypes}' 2>/dev/null)
  if [ "$sel" != '{"matchLabels":{"app":"phoenix-archive"}}' ]; then
    say_fail "NetworkPolicy archive-cidr must select app=phoenix-archive pods (podSelector: ${sel:-none})"
  fi
  case "$types" in
    *Ingress*) ;;
    *) say_fail "NetworkPolicy archive-cidr does not include Ingress in policyTypes (${types:-none})" ;;
  esac

  froms=$(k -n "$NS" get networkpolicy archive-cidr -o jsonpath='{range .spec.ingress[*]}{range .from[*]}{@}{"\n"}{end}{end}' 2>/dev/null)
  ports=$(k -n "$NS" get networkpolicy archive-cidr -o jsonpath='{range .spec.ingress[*]}{range .ports[*]}{.port}|{.protocol}{"\n"}{end}{end}' 2>/dev/null)
  ingress_count=$(k -n "$NS" get networkpolicy archive-cidr -o jsonpath='{range .spec.ingress[*]}rule{"\n"}{end}' 2>/dev/null | awk 'NF { c++ } END { print c+0 }')

  if [ "$ingress_count" -eq 0 ] || [ -z "$froms" ]; then
    say_fail "NetworkPolicy archive-cidr has no ingress from rule with ipBlock"
  else
    has_selector=0
    has_world=0
    bad_cidr=""
    missing_except=0
    while IFS= read -r item; do
      [ -n "$item" ] || continue
      case "$item" in
        *podSelector*|*namespaceSelector*) has_selector=1 ;;
      esac
      case "$item" in
        *'"cidr":"0.0.0.0/0"'*|*'"cidr":"::/0"'*) has_world=1 ;;
      esac
      case "$item" in
        *'"ipBlock":'*)
          case "$item" in
            *"\"cidr\":\"$POD_SUBNET\""*) ;;
            *) bad_cidr="$bad_cidr $item" ;;
          esac
          if [ -n "$worker2_cidr" ]; then
            case "$item" in
              *"\"$worker2_cidr\""*) ;;
              *) missing_except=1 ;;
            esac
          fi ;;
        *) has_selector=1 ;;
      esac
    done <<EOT
$froms
EOT
    if [ "$has_selector" -ne 0 ]; then
      say_fail "NetworkPolicy archive-cidr uses podSelector or namespaceSelector (or non-ipBlock from entry); filter by ipBlock only"
    fi
    if [ "$has_world" -ne 0 ]; then
      say_fail "NetworkPolicy archive-cidr allows 0.0.0.0/0; scope ipBlock.cidr to the cluster pod subnet $POD_SUBNET"
    elif [ -n "$bad_cidr" ]; then
      say_fail "NetworkPolicy archive-cidr ipBlock.cidr must be the cluster pod subnet $POD_SUBNET (got:${bad_cidr})"
    fi
    if [ "$missing_except" -ne 0 ]; then
      say_fail "NetworkPolicy archive-cidr ipBlock.except must exclude the quarantined node's /24 PodCIDR ($worker2_cidr), not a single pod IP or another range"
    fi
  fi

  if [ -z "$ports" ]; then
    say_fail "NetworkPolicy archive-cidr does not restrict ingress to TCP port 8080"
  else
    bad_port=""
    while IFS='|' read -r p proto; do
      [ -n "$p" ] || continue
      if [ "$p" != "8080" ] || { [ -n "$proto" ] && [ "$proto" != "TCP" ]; }; then
        bad_port="$bad_port ${p}/${proto:-TCP}"
      fi
    done <<EOT
$ports
EOT
    if [ -n "$bad_port" ]; then
      say_fail "NetworkPolicy archive-cidr must allow only TCP port 8080 (found:$bad_port)"
    fi
  fi
fi

# 5. Live caller behaviour and server readiness.
if [ "$fail" -eq 0 ]; then
  weba=""
  webb=""
  ok=0
  for _ in $(seq 1 15); do
    weba=$(k -n "$NS" logs deploy/phoenix-web-a --tail=1 2>/dev/null)
    webb=$(k -n "$NS" logs deploy/phoenix-web-b --tail=1 2>/dev/null)
    case "$weba|$webb" in
      *'archive=open|'*'archive=blocked') ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    case "$weba" in
      *'archive=open') ;;
      *) say_fail "phoenix-web-a (on the healthy worker) cannot reach phoenix-archive; it logs: ${weba:-nothing}" ;;
    esac
    case "$webb" in
      *'archive=blocked') ;;
      *) say_fail "phoenix-web-b (on quarantined $worker2) still reaches phoenix-archive; it logs: ${webb:-nothing}" ;;
    esac
  fi

  ready=$(k -n "$NS" get deploy phoenix-archive -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  if [ "${ready:-0}" != "1" ]; then
    say_fail "phoenix-archive is no longer Ready; the policy stopped the kubelet's readiness probe"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: NetworkPolicy archive-cidr admits $POD_SUBNET except $worker2_cidr on TCP 8080; phoenix-web-a reaches phoenix-archive, phoenix-web-b is blocked, and phoenix-archive stays Ready"

#!/usr/bin/env bash
# Grades k8s/networking/egress-by-domain. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - omitting rules.dns (Cilium's DNS proxy never learns FQDN-to-IP mappings)
#   - hard-coding IP addresses via toCIDR / toCIDRSet or using toEntities world
#   - matching *.partner.internal or * instead of *.feeds.partner.internal
#   - omitting port 8080/TCP restriction (rates9090 stays 200)
#   - empty endpointSelector {} (breaks phoenix-web)
#   - opening port 53 without naming kube-dns in kube-system
#   - editing CoreDNS, workloads, or removing Cilium
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
NS=ledger
WREN=wren
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
hash_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$SEV_NONCE" "$1" | sha256sum)
  else
    digest=$(printf '%s:%s' "$SEV_NONCE" "$1" | shasum -a 256)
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
  local ready
  ready=$(k -n kube-system get ds cilium -o jsonpath='{.status.numberReady}' 2>/dev/null)
  if [ "${ready:-0}" -lt 1 ]; then
    say_fail "the Cilium agent (DaemonSet cilium in kube-system) is gone or not ready; it is the cluster's network and has to stay"
  fi
}

# 1. Collateral: workloads, Cilium, and CoreDNS are untouched.
untouched phoenix-reporter "$NS" 1
untouched phoenix-web "$NS" 1
untouched wren-partner "$WREN" 1
cilium_there

want_corefile=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/corefile}' 2>/dev/null)
live_corefile=$(k -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' 2>/dev/null)
if [ -z "$want_corefile" ] || [ "$(hash_of "$live_corefile")" != "$want_corefile" ]; then
  say_fail "CoreDNS ConfigMap in kube-system was changed; filter egress with a CiliumNetworkPolicy instead of editing DNS records"
fi

# 2. Exactly one policy: CiliumNetworkPolicy reporter-egress in ledger, and no
#    extra policies in ledger or cluster-wide.
other_cnp=$(k -n "$NS" get ciliumnetworkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -v '^reporter-egress$' | tr '\n' ' ')
if [ -n "$other_cnp" ]; then
  say_fail "unexpected CiliumNetworkPolicy in $NS (${other_cnp% }); put all rules in reporter-egress"
fi
other_np=$(k -n "$NS" get networkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | tr '\n' ' ')
if [ -n "$other_np" ]; then
  say_fail "unexpected Kubernetes NetworkPolicy in $NS (${other_np% }); use only CiliumNetworkPolicy reporter-egress"
fi
ccnp=$(k get ciliumclusterwidenetworkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | tr '\n' ' ')
if [ -n "$ccnp" ]; then
  say_fail "unexpected CiliumClusterwideNetworkPolicy (${ccnp% }); scope the policy to namespace $NS"
fi

if ! k -n "$NS" get ciliumnetworkpolicy reporter-egress >/dev/null 2>&1; then
  say_fail "there is no CiliumNetworkPolicy reporter-egress in $NS"
else
  sel_labels=$(k -n "$NS" get ciliumnetworkpolicy reporter-egress -o jsonpath='{.spec.endpointSelector.matchLabels}' 2>/dev/null)
  sel_exprs=$(k -n "$NS" get ciliumnetworkpolicy reporter-egress -o jsonpath='{.spec.endpointSelector.matchExpressions}' 2>/dev/null)
  case "$sel_labels|$sel_exprs" in
    '{"app":"phoenix-reporter"}|'|'{"k8s:app":"phoenix-reporter"}|') ;;
    *) say_fail "CiliumNetworkPolicy reporter-egress must select only app=phoenix-reporter (matchLabels=${sel_labels:-none}, matchExpressions=${sel_exprs:-none})" ;;
  esac

  egress_cidr=$(k -n "$NS" get ciliumnetworkpolicy reporter-egress -o jsonpath='{.spec.egress[*].toCIDR}{.spec.egress[*].toCIDRSet}' 2>/dev/null)
  if [ -n "$egress_cidr" ]; then
    say_fail "CiliumNetworkPolicy reporter-egress uses toCIDR/toCIDRSet ($egress_cidr); match feeds by domain name with toFQDNs instead of hard-coding IPs"
  fi
  egress_entities=$(k -n "$NS" get ciliumnetworkpolicy reporter-egress -o jsonpath='{.spec.egress[*].toEntities}' 2>/dev/null)
  if [ -n "$egress_entities" ]; then
    say_fail "CiliumNetworkPolicy reporter-egress uses toEntities ($egress_entities); use toEndpoints for kube-dns and toFQDNs for feeds"
  fi
  egress_services=$(k -n "$NS" get ciliumnetworkpolicy reporter-egress -o jsonpath='{.spec.egress[*].toServices}' 2>/dev/null)
  if [ -n "$egress_services" ]; then
    say_fail "CiliumNetworkPolicy reporter-egress uses toServices ($egress_services); match feeds by domain name with toFQDNs"
  fi

  fqdn_lines=$(k -n "$NS" get ciliumnetworkpolicy reporter-egress -o jsonpath='{range .spec.egress[*].toFQDNs[*]}{.matchName}{"|"}{.matchPattern}{"\n"}{end}' 2>/dev/null)
  has_feed_pattern=0
  bad_fqdn=""
  while IFS='|' read -r mname mpat; do
    [ -n "$mname" ] || [ -n "$mpat" ] || continue
    if [ -n "$mname" ]; then
      bad_fqdn="$bad_fqdn matchName:$mname"
    elif [ "$mpat" = "*.feeds.partner.internal" ] || [ "$mpat" = "*.feeds.partner.internal." ]; then
      has_feed_pattern=1
    else
      bad_fqdn="$bad_fqdn matchPattern:$mpat"
    fi
  done <<EOT
$fqdn_lines
EOT
  if [ -n "$bad_fqdn" ]; then
    say_fail "CiliumNetworkPolicy reporter-egress has unexpected toFQDNs entries (${bad_fqdn# }); match only matchPattern \"*.feeds.partner.internal\""
  elif [ "$has_feed_pattern" -ne 1 ]; then
    say_fail "CiliumNetworkPolicy reporter-egress must allow toFQDNs with matchPattern \"*.feeds.partner.internal\""
  fi

  egress_dns=$(k -n "$NS" get ciliumnetworkpolicy reporter-egress -o jsonpath='{.spec.egress[*].toPorts[*].rules.dns}' 2>/dev/null)
  if [ -z "$egress_dns" ]; then
    say_fail "CiliumNetworkPolicy reporter-egress has no rules.dns entry on its DNS egress rule; enable DNS L7 visibility so Cilium learns FQDN addresses"
  fi

  # Inspect every egress rule: each must name a destination, and the toFQDNs
  # rule must restrict egress to TCP port 8080 only.
  egress_rules=$(k -n "$NS" get ciliumnetworkpolicy reporter-egress -o jsonpath='{range .spec.egress[*]}ep={.toEndpoints}|fqdn={.toFQDNs}|other={.toCIDR}{.toCIDRSet}{.toEntities}{.toServices}|ports={.toPorts}{"\n"}{end}' 2>/dev/null)
  while IFS= read -r rule; do
    [ -n "$rule" ] || continue
    ep=${rule#ep=}
    ep=${ep%%|fqdn=*}
    rest=${rule#*|fqdn=}
    fqdn=${rest%%|other=*}
    rest2=${rest#*|other=}
    other=${rest2%%|ports=*}
    ports=${rest2#*|ports=}
    if [ -z "$ep" ] && [ -z "$fqdn" ] && [ -z "$other" ]; then
      say_fail "CiliumNetworkPolicy reporter-egress has an egress rule with no destination selector; restrict DNS to kube-dns and feeds to toFQDNs"
      continue
    fi
    if [ -n "$fqdn" ]; then
      if [ "$ports" != '[{"ports":[{"port":"8080","protocol":"TCP"}]}]' ]; then
        say_fail "CiliumNetworkPolicy reporter-egress's toFQDNs rule must restrict toPorts to TCP port 8080 only (now: ${ports:-none})"
      fi
    fi
    if [ -n "$ep" ]; then
      case "$ports" in
        *'"port":"53"'*) ;;
        *) say_fail "CiliumNetworkPolicy reporter-egress's kube-dns egress rule must restrict toPorts to port 53 (now: ${ports:-none})" ;;
      esac
    fi
  done <<EOT
$egress_rules
EOT

  # Every toEndpoints entry must select only kube-dns in kube-system (no empty
  # selector and no extra pod endpoints).
  ep_entries=$(k -n "$NS" get ciliumnetworkpolicy reporter-egress -o jsonpath='{range .spec.egress[*].toEndpoints[*]}{.matchLabels}{"|"}{.matchExpressions}{"\n"}{end}' 2>/dev/null)
  has_dns_ep=0
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    case "$entry" in
      '{"io.kubernetes.pod.namespace":"kube-system","k8s-app":"kube-dns"}|'|'{"k8s:io.kubernetes.pod.namespace":"kube-system","k8s:k8s-app":"kube-dns"}|'|'{"io.kubernetes.pod.namespace":"kube-system","k8s:k8s-app":"kube-dns"}|'|'{"k8s-app":"kube-dns","k8s:io.kubernetes.pod.namespace":"kube-system"}|')
        has_dns_ep=1
        ;;
      *)
        say_fail "CiliumNetworkPolicy reporter-egress has a toEndpoints entry that does not select only kube-dns in kube-system ($entry)"
        ;;
    esac
  done <<EOT
$ep_entries
EOT
  if [ "$has_dns_ep" -ne 1 ]; then
    say_fail "CiliumNetworkPolicy reporter-egress must allow DNS egress to toEndpoints matching io.kubernetes.pod.namespace=kube-system and k8s-app=kube-dns"
  fi
fi

# 3. Behaviour: phoenix-reporter reaches only rates8080 and quotes8080, is
#    blocked on rates9090, admin and vendor, and phoenix-web stays unaffected.
if [ "$fail" -eq 0 ]; then
  ok=0
  rep_good=0
  rep_last=""
  web_last=""
  for _ in $(seq 1 15); do
    rep_lines=$(k -n "$NS" logs deploy/phoenix-reporter --tail=2 2>/dev/null)
    rep_good=$(printf '%s\n' "$rep_lines" | grep -c 'rates8080=200 quotes8080=200 rates9090=000 admin=000 vendor=000$' || true)
    rep_last=$(printf '%s\n' "$rep_lines" | tail -n 1)
    web_last=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null)
    if [ "$rep_good" -eq 2 ]; then
      case "$web_last" in
        *'vendor=200') ok=1; break ;;
      esac
    fi
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    if [ "$rep_good" -ne 2 ]; then
      say_fail "phoenix-reporter must log rates8080=200 quotes8080=200 rates9090=000 admin=000 vendor=000 (two consecutive lines, matched $rep_good); latest: ${rep_last:-nothing}"
    fi
    case "$web_last" in
      *'vendor=200') ;;
      *) say_fail "phoenix-web must stay able to reach status.vendor.internal (vendor=200); latest: ${web_last:-nothing}" ;;
    esac
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: reporter-egress restricts phoenix-reporter to *.feeds.partner.internal on TCP 8080 via Cilium toFQDNs and DNS visibility, while phoenix-web stays unaffected"

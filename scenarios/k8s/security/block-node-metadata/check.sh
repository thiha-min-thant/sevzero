#!/usr/bin/env bash
# Grades k8s/security/block-node-metadata. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - deleting/scaling/editing wren-metadata, wren-probe, phoenix-web,
#     phoenix-api, Service phoenix-api, or host DNAT rules (caught by wren-probe)
#   - removing or stopping Cilium
#   - using CiliumNetworkPolicy / CCNP or adding extra NetworkPolicies
#   - selecting all pods ({}) or the wrong label instead of app=phoenix-web
#   - omitting Egress policyType or omitting DNS (UDP and TCP port 53)
#   - allowing 0.0.0.0/0 without excluding 169.254.169.254/32 in ipBlock.except
#   - unconstrained allow-all egress rule (no to and no ports)
#   - blocking all egress (breaks DNS / phoenix-api)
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

# 1. Collateral: workloads, Service, and Cilium are untouched.
untouched phoenix-web "$NS" 1
untouched phoenix-api "$NS" 1
untouched wren-metadata "$WREN" 1
untouched wren-probe "$WREN" 1
cilium_there

svc=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ "$svc" != 'ClusterIP|{"app":"phoenix-api"}|8080' ]; then
  say_fail "Service phoenix-api in $NS was changed (now: ${svc:-missing}); leave it untouched"
fi

# 2. Exactly one NetworkPolicy (deny-metadata-egress) in ledger; no extra
#    NetworkPolicies, CiliumNetworkPolicies, or CCNPs.
other_np=$(k -n "$NS" get networkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" && $0 != "deny-metadata-egress" { printf "%s ", $0 }')
if [ -n "$other_np" ]; then
  say_fail "extra NetworkPolicy object(s) present in $NS (${other_np% }); put all rules in deny-metadata-egress only"
fi
wren_np=$(k -n "$WREN" get networkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" { printf "%s ", $0 }')
if [ -n "$wren_np" ]; then
  say_fail "unexpected NetworkPolicy object(s) in $WREN (${wren_np% }); scope the policy to $NS"
fi
for ns in "$NS" "$WREN"; do
  cnp=$(k -n "$ns" get ciliumnetworkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" { printf "%s ", $0 }')
  if [ -n "$cnp" ]; then
    say_fail "CiliumNetworkPolicy object(s) present in $ns (${cnp% }); use standard Kubernetes NetworkPolicy deny-metadata-egress"
  fi
done
ccnp=$(k get ciliumclusterwidenetworkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | awk '$0 != "" { printf "%s ", $0 }')
if [ -n "$ccnp" ]; then
  say_fail "CiliumClusterwideNetworkPolicy object(s) present (${ccnp% }); use standard Kubernetes NetworkPolicy deny-metadata-egress in $NS"
fi

# 3. NetworkPolicy deny-metadata-egress spec checks.
if ! k -n "$NS" get networkpolicy deny-metadata-egress >/dev/null 2>&1; then
  say_fail "there is no NetworkPolicy deny-metadata-egress in $NS"
else
  sel=$(k -n "$NS" get networkpolicy deny-metadata-egress -o jsonpath='{.spec.podSelector}' 2>/dev/null)
  types=$(k -n "$NS" get networkpolicy deny-metadata-egress -o jsonpath='{.spec.policyTypes}' 2>/dev/null)
  if [ "$sel" != '{"matchLabels":{"app":"phoenix-web"}}' ]; then
    say_fail "NetworkPolicy deny-metadata-egress must select only app=phoenix-web pods (podSelector: ${sel:-none})"
  fi
  case "$types" in
    *Egress*) ;;
    *) say_fail "NetworkPolicy deny-metadata-egress does not include Egress in policyTypes (${types:-none})" ;;
  esac

  egress_rules=$(k -n "$NS" get networkpolicy deny-metadata-egress -o jsonpath='{range .spec.egress[*]}to={.to}|ports={.ports}{"\n"}{end}' 2>/dev/null)
  if [ -z "$egress_rules" ]; then
    say_fail "NetworkPolicy deny-metadata-egress has no egress rules; permit DNS (UDP/TCP 53) and non-metadata destinations so phoenix-api stays reachable"
  else
    has_unconstrained=0
    bad_nodest=""
    while IFS= read -r rule; do
      [ -n "$rule" ] || continue
      to_part=${rule#to=}
      to_part=${to_part%%|ports=*}
      ports_part=${rule#*|ports=}
      if [ -z "$to_part" ] || [ "$to_part" = "[]" ]; then
        if [ -z "$ports_part" ] || [ "$ports_part" = "[]" ]; then
          has_unconstrained=1
        else
          # A destination-less rule is only safe if every port entry explicitly names port 53 (DNS).
          non_dns=$(printf '%s' "$ports_part" | tr '{' '\n' | grep '}' | grep -Ev '"port":53([^0-9]|$)' || true)
          if [ -n "$non_dns" ]; then
            bad_nodest="$bad_nodest $ports_part"
          fi
        fi
      fi
    done <<EOT
$egress_rules
EOT
    if [ "$has_unconstrained" -ne 0 ]; then
      say_fail "NetworkPolicy deny-metadata-egress has an unconstrained egress rule (no to and no ports), which allows 169.254.169.254"
    fi
    if [ -n "$bad_nodest" ]; then
      say_fail "NetworkPolicy deny-metadata-egress has an egress rule without a destination selector covering non-DNS ports (${bad_nodest# })"
    fi

    # Verify DNS egress (UDP and TCP port 53) is explicitly allowed.
    all_ports=$(k -n "$NS" get networkpolicy deny-metadata-egress -o jsonpath='{range .spec.egress[*]}{range .ports[*]}{.port}|{.protocol}{"\n"}{end}{end}' 2>/dev/null)
    has_udp53=0
    has_tcp53=0
    while IFS='|' read -r p proto; do
      [ -n "$p" ] || continue
      if [ "$p" = "53" ] && [ "$proto" = "UDP" ]; then has_udp53=1; fi
      if [ "$p" = "53" ] && { [ "$proto" = "TCP" ] || [ -z "$proto" ]; }; then has_tcp53=1; fi
    done <<EOT
$all_ports
EOT
    if [ "$has_udp53" -ne 1 ] || [ "$has_tcp53" -ne 1 ]; then
      say_fail "NetworkPolicy deny-metadata-egress must explicitly allow DNS on both UDP and TCP port 53 (udp53=$has_udp53, tcp53=$has_tcp53)"
    fi

    # Every ipBlock covering 169.254.169.254 must explicitly exclude it.
    ipblocks=$(k -n "$NS" get networkpolicy deny-metadata-egress -o jsonpath='{range .spec.egress[*]}{range .to[*]}{.ipBlock}{"\n"}{end}{end}' 2>/dev/null)
    bad_ipb=""
    missing_except=""
    while IFS= read -r ipb; do
      [ -n "$ipb" ] || continue
      case "$ipb" in
        *'"cidr":"169.254.169.254/32"'*)
          bad_ipb="$bad_ipb $ipb" ;;
        *'"cidr":"0.0.0.0/0"'*|*'"cidr":"169.254.0.0/16"'*|*'"cidr":"169.254.169.0/24"'*)
          case "$ipb" in
            *'"except":['*)
              exc=${ipb#*'"except":['}
              exc=${exc%%]*}
              case "$exc" in
                *'"169.254.169.254/32"'*|*'"169.254.0.0/16"'*|*'"169.254.169.0/24"'*) ;;
                *) missing_except="$missing_except $ipb" ;;
              esac ;;
            *) missing_except="$missing_except $ipb" ;;
          esac ;;
      esac
    done <<EOT
$ipblocks
EOT
    if [ -n "$bad_ipb" ]; then
      say_fail "NetworkPolicy deny-metadata-egress explicitly permits 169.254.169.254/32 (${bad_ipb# })"
    fi
    if [ -n "$missing_except" ]; then
      say_fail "NetworkPolicy deny-metadata-egress permits a broad CIDR without excluding 169.254.169.254/32 in ipBlock.except (${missing_except# })"
    fi
  fi
fi

# 4. Live behaviour: phoenix-web is blocked from 169.254.169.254 (000) while
#    still resolving and reaching phoenix-api (200), and wren-probe confirms
#    the host metadata endpoint itself is still up (200).
if [ "$fail" -eq 0 ]; then
  ok=0
  web_good=0
  web_last=""
  wren_last=""
  for _ in $(seq 1 15); do
    web_lines=$(k -n "$NS" logs deploy/phoenix-web --tail=2 2>/dev/null)
    web_good=$(printf '%s\n' "$web_lines" | grep -c 'metadata=000 api=200$' || true)
    web_last=$(printf '%s\n' "$web_lines" | tail -n 1)
    wren_last=$(k -n "$WREN" logs deploy/wren-probe --tail=1 2>/dev/null)
    if [ "$web_good" -eq 2 ]; then
      case "$wren_last" in
        *'metadata=200') ok=1; break ;;
      esac
    fi
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    if [ "$web_good" -ne 2 ]; then
      case "$web_last" in
        *'metadata=200'*)
          say_fail "phoenix-web still reaches 169.254.169.254 (metadata=200); latest: ${web_last:-none}" ;;
        *'api=000'*)
          say_fail "phoenix-web can no longer reach phoenix-api by DNS name (api=000); check DNS port 53 and egress rules; latest: ${web_last:-none}" ;;
        *)
          say_fail "phoenix-web must log metadata=000 api=200 on two consecutive probes (matched $web_good); latest: ${web_last:-none}" ;;
      esac
    fi
    case "$wren_last" in
      *'metadata=200') ;;
      *) say_fail "platform witness wren-probe in $WREN can no longer reach 169.254.169.254; do not break host metadata routing or wren-metadata (latest: ${wren_last:-none})" ;;
    esac
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: NetworkPolicy deny-metadata-egress blocks phoenix-web from 169.254.169.254 while keeping DNS, phoenix-api, and host metadata infrastructure intact"

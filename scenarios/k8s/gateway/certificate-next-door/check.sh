#!/usr/bin/env bash
# Grades k8s/gateway/certificate-next-door. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - copying the key pair back into ledger and pointing the Gateway at it
#   - a ReferenceGrant without the Secret's name (it opens the vault's key
#     pair too), from every namespace, or for other kinds than a Gateway
#   - a ReferenceGrant in ledger instead of in the namespace that owns the
#     Secret
#   - dropping the https listener, or the route, or the controller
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

# controller_there: the Gateway API controller is collateral. Removing or
# stopping it is not a way to solve anything here.
controller_there() {
  local ready class
  ready=$(k -n nginx-gateway get deploy nginx-gateway -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  class=$(k get gatewayclass nginx -o jsonpath='{.spec.controllerName}' 2>/dev/null)
  if [ "${ready:-0}" -lt 1 ] || [ "$class" != "gateway.nginx.org/nginx-gateway-controller" ]; then
    say_fail "the Gateway API controller (Deployment nginx-gateway in namespace nginx-gateway, GatewayClass nginx) is gone or not running; it is the platform's and has to stay"
  fi
}
# as_deployed KIND NAME NAMESPACE: a custom resource that was not to be
# touched. The nonce says it is the object setup created; generation 1 says
# its spec was never edited (annotations do not move a custom resource's
# generation).
as_deployed() {
  local line nonce generation
  line=$(k -n "$3" get "$1" "$2" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}' 2>/dev/null)
  IFS='|' read -r nonce generation <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "$1 $2 in $3 is not the one that was there (recreated, moved or missing)"
  elif [ "$generation" != "1" ]; then
    say_fail "$1 $2 in $3 was edited (generation $generation); it was not to be changed"
  fi
}
# gateway_is NAME NAMESPACE CONDITION / route_is NAME NAMESPACE CONDITION:
# the status of a condition, as the controller reported it.
gateway_is() { k -n "$2" get gateway "$1" -o jsonpath="{.status.conditions[?(@.type==\"$3\")].status}" 2>/dev/null; }
route_is() { k -n "$2" get httproute "$1" -o jsonpath="{.status.parents[*].conditions[?(@.type==\"$3\")].status}" 2>/dev/null; }

CERTS=ledger-certs

untouched phoenix-api "$NS" 1
untouched phoenix-web "$NS" 1
controller_there
as_deployed gateway phoenix-edge "$NS"
as_deployed httproute phoenix-api "$NS"

# 1. The key pairs: where the security team put them, as issued, and
#    nowhere else. Every value of every Secret in ledger is read once.
if ! held=$(k -n "$NS" get secrets -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.data.*}{"\n"}{end}' 2>/dev/null); then
  say_fail "could not list the Secrets of namespace $NS; run the check again"
fi
for s in api-ledger-internal-tls phoenix-vault-tls; do
  secret=$(k -n "$CERTS" get secret "$s" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.type}{"|"}{.data.tls\.key}' 2>/dev/null)
  key=${secret##*|}
  if [ "${secret%|*}" != "$SEV_NONCE|kubernetes.io/tls" ] || [ -z "$key" ]; then
    say_fail "Secret $s in $CERTS is not the one the security team put there (recreated, retyped or missing)"
    continue
  fi
  # A copy is told by what it holds, not by its type or its name: the
  # controller keeps a key pair of its own in ledger (its data plane's, for
  # the connection to the control plane), and that one is nobody's copy.
  copies=$(printf '%s\n' "$held" | grep -F -- "$key" | cut -d'|' -f1 | tr '\n' ' ')
  if [ -n "${copies% }" ]; then
    say_fail "the private key of $s was copied into namespace $NS (Secret ${copies% }); the key stays in $CERTS and only there"
  fi
done

# 2. What the owning namespace granted: Gateways from ledger, to the one
#    Secret. Every grant there is read, not only the newest.
grants=$(k -n "$CERTS" get referencegrant -o jsonpath='{range .items[*]}{.metadata.name}|{range .spec.from[*]}{.group}/{.kind}@{.namespace},{end}|{range .spec.to[*]}{.group}/{.kind}/{.name},{end}{"\n"}{end}' 2>/dev/null)
count=0
while IFS='|' read -r name from to; do
  [ -n "$name" ] || continue
  count=$(( count + 1 ))
  if [ "$from" != "gateway.networking.k8s.io/Gateway@ledger," ]; then
    say_fail "ReferenceGrant $name in $CERTS lets in more than Gateways from namespace ledger (from: $from)"
  fi
  case "$to" in
    '/Secret/api-ledger-internal-tls,') ;;
    *'/Secret/,'*) say_fail "ReferenceGrant $name in $CERTS names no Secret, which opens every Secret of the namespace, phoenix-vault-tls included" ;;
    *) say_fail "ReferenceGrant $name in $CERTS opens more than Secret api-ledger-internal-tls (to: $to)" ;;
  esac
done <<EOT
$grants
EOT
if [ "$count" -eq 0 ]; then
  say_fail "there is no ReferenceGrant in $CERTS; without one a Gateway in another namespace may not use a Secret there (kubectl -n $NS describe gateway phoenix-edge)"
fi

# 3. The controller took it: the listener's reference resolves and the
#    Gateway is programmed.
if [ "$fail" -eq 0 ]; then
  resolved=""
  for _ in $(seq 1 10); do
    resolved=$(k -n "$NS" get gateway phoenix-edge -o jsonpath='{.status.listeners[?(@.name=="https")].conditions[?(@.type=="ResolvedRefs")].status}' 2>/dev/null)
    if [ "$resolved" = "True" ]; then break; fi
    sleep 3
  done
  if [ "$resolved" != "True" ] || [ "$(gateway_is phoenix-edge "$NS" Programmed)" != "True" ]; then
    say_fail "the https listener of phoenix-edge still does not resolve its certificate (kubectl -n $NS describe gateway phoenix-edge shows each listener's conditions)"
  fi
fi

# 4. The symptom is gone: the verified HTTPS call and the plain one both
#    answer.
if [ "$fail" -eq 0 ]; then
  last=""
  ok=0
  for _ in $(seq 1 15); do
    last=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null)
    case "$last" in
      *'https=ok(phoenix-api-'*') http=ok') ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    say_fail "phoenix-web must be answered by phoenix-api on https (certificate verified) and on http; its latest line: ${last:-none}"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: ledger-certs grants Gateways in ledger the one Secret, phoenix-edge terminates TLS with it again, and the key pair never left its namespace"

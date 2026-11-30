#!/usr/bin/env bash
# Grades k8s/gateway/paths-and-headers. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - prefixes without the rewrite (the backends answer 404 for /api/...)
#   - an archive rule without the method (POST reaches phoenix-archive)
#   - a route without the hostname, or a catch-all rule (other is answered)
#   - two routes instead of one; a route on another Gateway
#   - setting the header in phoenix-web, or changing the Gateway, the
#     backends or the controller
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
# route_is NAME NAMESPACE CONDITION: the status of a condition, as the
# controller reported it.
route_is() { k -n "$2" get httproute "$1" -o jsonpath="{.status.parents[*].conditions[?(@.type==\"$3\")].status}" 2>/dev/null; }

untouched phoenix-api "$NS" 1
untouched phoenix-archive "$NS" 1
untouched phoenix-web "$NS" 1
controller_there
as_deployed gateway phoenix-edge "$NS"
for s in phoenix-api phoenix-archive; do
  svc=$(k -n "$NS" get svc "$s" -o jsonpath='{.spec.type}{"|"}{.spec.selector}{"|"}{.spec.ports[*].port}' 2>/dev/null)
  if [ "$svc" != "ClusterIP|{\"app\":\"$s\"}|8080" ]; then
    say_fail "Service $s was changed (now: ${svc:-missing}); the edge sits in front of it as it is"
  fi
done

# 1. One route, attached to the Gateway, for the one host, accepted.
routes=$(k -n "$NS" get httproute -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' 2>/dev/null)
line=$(k -n "$NS" get httproute phoenix-paths -o jsonpath='{.spec.parentRefs[*].name}{"|"}{.spec.hostnames}' 2>/dev/null)
if [ -z "$line" ]; then
  say_fail "there is no HTTPRoute phoenix-paths in $NS"
else
  if [ "${routes% }" != "phoenix-paths" ]; then
    say_fail "the brief asks for one HTTPRoute, phoenix-paths; $NS has: ${routes% }"
  fi
  if [ "${line%%|*}" != "phoenix-edge" ]; then
    say_fail "HTTPRoute phoenix-paths must be attached to Gateway phoenix-edge and only to it (parentRefs: ${line%%|*})"
  fi
  if [ "${line##*|}" != '["edge.ledger.internal"]' ]; then
    say_fail "HTTPRoute phoenix-paths must list the hostname edge.ledger.internal and no other (hostnames: ${line##*|})"
  fi
  if [ "$(route_is phoenix-paths "$NS" Accepted)" != "True" ] || [ "$(route_is phoenix-paths "$NS" ResolvedRefs)" != "True" ]; then
    say_fail "the controller has not accepted or resolved HTTPRoute phoenix-paths (kubectl -n $NS describe httproute phoenix-paths says why)"
  fi
fi

# 2. It behaves. The caller's line is the verdict, one part per sentence of
#    the brief; the controller needs a few seconds after a change.
if [ "$fail" -eq 0 ]; then
  last=""
  ok=0
  for _ in $(seq 1 15); do
    last=$(k -n "$NS" logs deploy/phoenix-web --tail=1 2>/dev/null)
    case "$last" in
      *' api=ok(phoenix-api-'*') header=ok(phoenix-edge) archive=ok(phoenix-archive-'*') post=404 other=404') ok=1; break ;;
    esac
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    case "$last" in
      *' api=ok(phoenix-api-'*) ;;
      *) say_fail "GET /api/hostname through the edge is not answered by a phoenix-api pod: the rule for /api, or its rewrite to /, is missing" ;;
    esac
    case "$last" in
      *' header=ok(phoenix-edge) '*) ;;
      *) say_fail "phoenix-api does not see the request header X-Ledger-Edge with the value phoenix-edge on requests under /api" ;;
    esac
    case "$last" in
      *' archive=ok(phoenix-archive-'*) ;;
      *) say_fail "GET /archive/hostname through the edge is not answered by a phoenix-archive pod: the rule for /archive, or its rewrite to /, is missing" ;;
    esac
    case "$last" in
      *' post=404 '*) ;;
      *) say_fail "a POST under /archive is not turned away with 404: the rule for /archive has to match the method GET" ;;
    esac
    case "$last" in
      *' other=404') ;;
      *) say_fail "a path outside /api and /archive is answered; nothing but those two prefixes may have a backend" ;;
    esac
    echo "       phoenix-web's latest line: ${last:-none}"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: one HTTPRoute sends /api to phoenix-api with the edge's header and GET /archive to phoenix-archive, both without their prefix, and nothing else"

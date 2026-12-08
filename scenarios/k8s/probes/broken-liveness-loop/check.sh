#!/usr/bin/env bash
# Grades k8s/probes/broken-liveness-loop. Exit 0 pass, 1 fail. One FAIL line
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

dep_line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}{.spec.template.spec.containers[*].name}{"|"}{.spec.template.spec.containers[*].image}{"|"}{.spec.template.spec.containers[0].args[*]}' 2>/dev/null)
IFS='|' read -r dep_nonce replicas names images args <<EOT
$dep_line
EOT

if [ "$dep_nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-api is missing or was recreated; edit it in place"
fi
if [ "$replicas" != "1" ] || [ "$names" != "api" ] || [ "$images" != "registry.k8s.io/e2e-test-images/agnhost:2.57" ] || [ "$args" != "netexec --http-port=8080" ]; then
  say_fail "Deployment phoenix-api must keep 1 replica, container api, its image, and its args (replicas: ${replicas:-0}; containers: ${names:-none}; images: ${images:-none}; args: ${args:-none})"
fi

probe_line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.spec.template.spec.containers[0].livenessProbe.httpGet.path}{"|"}{.spec.template.spec.containers[0].livenessProbe.httpGet.port}' 2>/dev/null)
IFS='|' read -r probe_path probe_port <<EOT
$probe_line
EOT

if [ -z "$probe_path" ] || [ -z "$probe_port" ]; then
  say_fail "phoenix-api has no HTTP livenessProbe; removing the liveness probe is not allowed"
else
  if [ "$probe_path" != "/healthz" ]; then
    say_fail "livenessProbe httpGet.path is '$probe_path'; expected /healthz"
  fi
  if [ "$probe_port" != "8080" ] && [ "$probe_port" != "http" ]; then
    say_fail "livenessProbe httpGet.port is '$probe_port'; expected 8080 (or named port http)"
  fi
fi

# Verify rollout settled to a single Ready pod with zero restarts.
pod=""
ready=""
restarts=""
count=0
i=0
while [ "$i" -lt 15 ]; do
  pods=$(k -n "$NS" get pods -l app=phoenix-api \
    -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"|"}{.status.containerStatuses[0].ready}{"|"}{.status.containerStatuses[0].restartCount}{"\n"}{end}' 2>/dev/null | grep '^|' || true)
  if [ -n "$pods" ]; then
    count=$(printf '%s\n' "$pods" | grep -c .)
  else
    count=0
  fi
  if [ "$count" -eq 1 ]; then
    IFS='|' read -r _ pod ready restarts <<EOT
$pods
EOT
    if [ "$ready" = "true" ] && [ "${restarts:-1}" = "0" ]; then
      break
    fi
  fi
  sleep 2
  i=$(( i + 1 ))
done

if [ "$count" -ne 1 ]; then
  say_fail "expected 1 active phoenix-api pod, found $count; wait for rollout to finish"
elif [ "$ready" != "true" ]; then
  say_fail "pod $pod is not Ready yet"
elif [ "${restarts:-1}" != "0" ]; then
  say_fail "pod $pod has ${restarts:-unknown} restarts; expected 0 restarts after rollout"
else
  # Confirm live HTTP 200 on /healthz through the apiserver pod proxy.
  # agnhost netexec returns HTTP 200 with an empty body on /healthz; kubectl
  # get --raw exits non-zero for any non-2xx response.
  if ! k get --raw "/api/v1/namespaces/$NS/pods/${pod}:8080/proxy/healthz" >/dev/null 2>&1; then
    say_fail "GET /healthz on ${pod}:8080 did not return HTTP 200"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-api has a working liveness probe, is Ready with 0 restarts, and answers HTTP 200 on /healthz"

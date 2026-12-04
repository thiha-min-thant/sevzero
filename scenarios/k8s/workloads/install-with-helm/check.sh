#!/usr/bin/env bash
# Grades k8s/workloads/install-with-helm. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
# Host script: bash 3.2, kubectl only (zero helm binary dependency).
#
# Rejects (reviewers can try them):
#   - running helm template | kubectl apply -f - (no Helm release Secret or
#     meta.helm.sh/* ownership annotations)
#   - hand-creating a fake Secret with type helm.sh/release.v1 and non-gzip data
#   - installing with chart defaults (1 replica, port 80, LOG_LEVEL=info,
#     default ServiceAccount, legacy migration Job enabled)
#   - installing with legacyHook.enabled=true and deleting the Job by hand
#   - swapping the container image/args or tampering with phoenix-web /
#     phoenix-helm-chart
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR" || exit 2

NS=ledger
OPS_NS=wren
RELEASE=phoenix-release
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
b64decode() {
  if printf 'YQ==' | base64 -d >/dev/null 2>&1; then
    base64 -d
  else
    base64 -D
  fi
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
# rolled_out DEPLOY NAMESPACE: every replica runs the current pod template
# and is ready and available. Waits up to 45 s; changes nothing.
rolled_out() {
  kubectl -n "$2" rollout status "deploy/$1" --timeout=45s >/dev/null 2>&1 || return 1
  local line want updated ready available total
  line=$(k -n "$2" get deploy "$1" -o jsonpath='{.spec.replicas}{"|"}{.status.updatedReplicas}{"|"}{.status.readyReplicas}{"|"}{.status.availableReplicas}{"|"}{.status.replicas}' 2>/dev/null)
  IFS='|' read -r want updated ready available total <<EOT
$line
EOT
  [ -n "$want" ] && [ "$updated" = "$want" ] && [ "$ready" = "$want" ] && [ "$available" = "$want" ] && [ "$total" = "$want" ]
}
live_pod() {
  local pods count
  pods=$(k -n "$2" get pods -l "app=$1" -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep '^|' | cut -d'|' -f2)
  count=$(printf '%s\n' "$pods" | grep -c . || true)
  if [ "$count" -eq 1 ]; then
    printf '%s' "$pods"
  fi
}
check_helm_meta() {
  local kind=$1 name=$2 meta_line
  meta_line=$(k -n "$NS" get "$kind" "$name" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}{"|"}{.metadata.annotations.meta\.helm\.sh/release-name}{"|"}{.metadata.annotations.meta\.helm\.sh/release-namespace}' 2>/dev/null)
  if [ -z "$meta_line" ]; then
    return 1
  fi
  if [ "$meta_line" != "Helm|$RELEASE|$NS" ]; then
    say_fail "$kind/$name in $NS is missing genuine Helm release ownership metadata (got '${meta_line}'; expected managed-by=Helm and meta.helm.sh/release-name=$RELEASE, release-namespace=$NS — install with helm, not helm template | kubectl apply)"
  fi
  return 0
}

# 1. Collateral: phoenix-web in ledger and staged chart ConfigMap in wren.
untouched phoenix-web "$NS" 1
chart_cm=$(k -n "$OPS_NS" get configmap phoenix-helm-chart -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.immutable}' 2>/dev/null)
if [ "$chart_cm" != "$SEV_NONCE|true" ]; then
  say_fail "ConfigMap phoenix-helm-chart in $OPS_NS is not the staged chart that was there (recreated or missing); it was not to be touched"
fi

# 2. Genuine deployed Helm release Secret in ledger.
rel_lines=$(k -n "$NS" get secrets -l "owner=helm,name=$RELEASE,status=deployed" -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.type}{"|"}{.data.release}{"\n"}{end}' 2>/dev/null)
rel_count=$(printf '%s\n' "$rel_lines" | grep -c . || true)
if [ "$rel_count" -eq 0 ]; then
  say_fail "no deployed Helm release Secret found in $NS for release $RELEASE (install the chart with helm install, not kubectl apply)"
else
  rel_first=$(printf '%s\n' "$rel_lines" | sort | tail -n 1)
  IFS='|' read -r rel_secret rel_type rel_data <<EOT
$rel_first
EOT
  if [ "$rel_type" != "helm.sh/release.v1" ]; then
    say_fail "Helm release Secret $rel_secret has type '${rel_type:-unset}'; expected helm.sh/release.v1"
  fi
  if [ -z "$rel_data" ]; then
    say_fail "Helm release Secret $rel_secret has empty .data.release"
  else
    rel_json=$(printf '%s' "$rel_data" | b64decode 2>/dev/null | b64decode 2>/dev/null | gzip -dc 2>/dev/null || true)
    if [ -z "$rel_json" ]; then
      say_fail "Helm release Secret $rel_secret does not hold valid gzip-encoded Helm release data"
    else
      if ! printf '%s\n' "$rel_json" | grep "\"name\":\"$RELEASE\"" >/dev/null \
        || ! printf '%s\n' "$rel_json" | grep "\"namespace\":\"$NS\"" >/dev/null \
        || ! printf '%s\n' "$rel_json" | grep '"status":"deployed"' >/dev/null \
        || ! printf '%s\n' "$rel_json" | grep '"name":"phoenix-api"' >/dev/null; then
        say_fail "Helm release Secret $rel_secret does not match a deployed phoenix-api release named $RELEASE in $NS"
      fi
      if printf '%s\n' "$rel_json" | grep 'phoenix-release-legacy-migrate' >/dev/null; then
        say_fail "Helm release $RELEASE was rendered with legacyHook.enabled=true (legacy migration Job appears in the release manifest); upgrade or reinstall with legacyHook.enabled=false"
      fi
    fi
  fi
fi

# 3. Deployment phoenix-release-api: Helm ownership, replicas=2, SA, image/args, envFrom.
if ! check_helm_meta deployment phoenix-release-api; then
  say_fail "Deployment phoenix-release-api does not exist in namespace $NS"
else
  dep_line=$(k -n "$NS" get deploy phoenix-release-api -o jsonpath='{.spec.replicas}{"|"}{.spec.template.spec.serviceAccountName}{"|"}{.spec.template.spec.containers[*].name}{"|"}{.spec.template.spec.containers[0].image}{"|"}{.spec.template.spec.containers[0].envFrom[*].configMapRef.name}' 2>/dev/null)
  IFS='|' read -r dep_replicas dep_sa c_names c_image c_envfrom <<EOT
$dep_line
EOT
  live_cmd=$(k -n "$NS" get deploy phoenix-release-api -o jsonpath='{.spec.template.spec.containers[0].command}' 2>/dev/null)
  live_args=$(k -n "$NS" get deploy phoenix-release-api -o jsonpath='{.spec.template.spec.containers[0].args}' 2>/dev/null)
  if [ "$dep_replicas" != "2" ]; then
    say_fail "Deployment phoenix-release-api asks for ${dep_replicas:-0} replicas; expected 2 (override replicaCount=2)"
  fi
  if [ "$dep_sa" != "phoenix-release-sa" ]; then
    say_fail "Deployment phoenix-release-api uses ServiceAccount '${dep_sa:-default}'; expected phoenix-release-sa"
  fi
  if [ "$c_names" != "server" ]; then
    say_fail "Deployment phoenix-release-api containers are '${c_names:-none}'; expected server from the chart"
  fi
  if [ "$c_image" != "registry.k8s.io/e2e-test-images/agnhost:2.57" ]; then
    say_fail "Deployment phoenix-release-api runs image '${c_image:-none}'; keep the chart image registry.k8s.io/e2e-test-images/agnhost:2.57"
  fi
  if [ -n "$live_cmd" ] || [ "$live_args" != '["netexec","--http-port=8080"]' ]; then
    say_fail "Deployment phoenix-release-api command/args changed from the chart template"
  fi
  if ! printf '%s\n' "$c_envfrom" | tr ' ' '\n' | grep '^phoenix-release-config$' >/dev/null; then
    say_fail "Deployment phoenix-release-api does not load envFrom ConfigMap phoenix-release-config"
  fi
  if ! rolled_out phoenix-release-api "$NS"; then
    say_fail "Deployment phoenix-release-api in $NS does not have 2 ready replicas yet (kubectl -n $NS describe deploy phoenix-release-api)"
  fi
fi

# 4. Service phoenix-release-api: Helm ownership, ClusterIP on port 8080, 2 endpoints.
if ! check_helm_meta service phoenix-release-api; then
  say_fail "Service phoenix-release-api does not exist in namespace $NS"
else
  svc_line=$(k -n "$NS" get svc phoenix-release-api -o jsonpath='{.spec.type}{"|"}{.spec.clusterIP}{"|"}{.spec.ports[*].port}{"|"}{.spec.ports[0].targetPort}' 2>/dev/null)
  IFS='|' read -r svc_type svc_ip svc_ports svc_target <<EOT
$svc_line
EOT
  if [ "$svc_type" != "ClusterIP" ] || [ "$svc_ip" = "None" ] || [ -z "$svc_ip" ]; then
    say_fail "Service phoenix-release-api has type '${svc_type:-unset}' and clusterIP '${svc_ip:-unset}'; expected ClusterIP"
  fi
  if [ "$svc_ports" != "8080" ]; then
    say_fail "Service phoenix-release-api port is '${svc_ports:-none}'; expected 8080 (override service.port=8080)"
  fi
  if [ "$svc_target" != "http" ]; then
    say_fail "Service phoenix-release-api targetPort is '${svc_target:-unset}'; expected http"
  fi
  behind=$(k -n "$NS" get endpointslices -l kubernetes.io/service-name=phoenix-release-api -o jsonpath='{range .items[*]}{range .endpoints[?(@.conditions.ready==true)]}{.targetRef.name}{"\n"}{end}{end}' 2>/dev/null)
  api_pods=$(printf '%s\n' "$behind" | grep -c '^phoenix-release-api-' || true)
  others=$(printf '%s\n' "$behind" | grep -v '^phoenix-release-api-' | grep -c . || true)
  if [ "$others" -gt 0 ]; then
    say_fail "Service phoenix-release-api targets $others non-phoenix-release-api pods"
  fi
  if [ "$api_pods" -ne 2 ]; then
    say_fail "Service phoenix-release-api has $api_pods ready endpoint(s); expected 2 phoenix-release-api pods"
  fi
fi

# 5. ConfigMap phoenix-release-config: Helm ownership and LOG_LEVEL=warn.
if ! check_helm_meta configmap phoenix-release-config; then
  say_fail "ConfigMap phoenix-release-config does not exist in namespace $NS"
else
  log_level=$(k -n "$NS" get configmap phoenix-release-config -o jsonpath='{.data.LOG_LEVEL}' 2>/dev/null)
  if [ "$log_level" != "warn" ]; then
    say_fail "ConfigMap phoenix-release-config has LOG_LEVEL='${log_level:-unset}'; expected warn (override config.logLevel=warn)"
  fi
fi

# 6. ServiceAccount phoenix-release-sa: Helm ownership.
if ! check_helm_meta serviceaccount phoenix-release-sa; then
  say_fail "ServiceAccount phoenix-release-sa does not exist in namespace $NS (override serviceAccount.create=true and serviceAccount.name=phoenix-release-sa)"
fi

# 7. Zero Jobs in ledger (legacyHook.enabled must be false).
jobs=$(k -n "$NS" get jobs -o name 2>/dev/null)
if [ -n "$jobs" ]; then
  say_fail "found Job(s) in $NS (${jobs}); disable legacyHook.enabled=false so no legacy migration Job is created"
fi

# 8. Live behaviour: phoenix-web receives HTTP 200 from phoenix-release-api.
if [ "$fail" -eq 0 ]; then
  web_pod=$(live_pod phoenix-web "$NS")
  if [ -z "$web_pod" ]; then
    say_fail "cannot find the single live phoenix-web pod in $NS"
  else
    ok=0
    hits=0
    last=""
    for _ in $(seq 1 12); do
      recent=$(k -n "$NS" logs "$web_pod" --tail=5 2>/dev/null)
      last=$(printf '%s\n' "$recent" | tail -n 1)
      hits=$(printf '%s\n' "$recent" | grep -c 'HTTP 200 from phoenix-release-api' || true)
      if [ "$hits" -ge 3 ]; then
        ok=1
        break
      fi
      sleep 3
    done
    if [ "$ok" -ne 1 ]; then
      say_fail "only $hits of phoenix-web's last five log lines show HTTP 200 from phoenix-release-api (latest: ${last:-nothing}). CoreDNS caches a negative DNS answer for up to 30 s after the Service appears"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: Helm release phoenix-release is deployed in ledger with 2 replicas, port 8080, LOG_LEVEL=warn, ServiceAccount phoenix-release-sa, no legacy Jobs, and phoenix-web receives HTTP 200"

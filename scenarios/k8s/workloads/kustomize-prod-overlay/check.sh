#!/usr/bin/env bash
# Grades k8s/workloads/kustomize-prod-overlay. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - applying the base directly without namePrefix/namespace overlay
#   - disabling Kustomize's content-hash suffix or creating an unhashed
#     ConfigMap prod-phoenix-settings by hand
#   - faking a non-Kustomize hash suffix on prod-phoenix-settings-<suffix>
#   - hardcoding LOG_LEVEL/LEDGER_TIER literals instead of wiring the hashed ConfigMap
#   - leaving environment: production off the pod template or Service/ConfigMap
#   - keeping 1 replica or the base 64Mi memory limit, or swapping image/args
#   - editing or deleting phoenix-kustomize-base or phoenix-web
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR" || exit 2

NS=ledger
OPS_NS=wren
# Deterministic Kustomize ConfigMap content hash for
# {"data":{"LEDGER_TIER":"production","LOG_LEVEL":"warn"},"kind":"ConfigMap","name":""}
# (sha256[:10] transliterated 013ae->ghkmt).
EXPECTED_HASH=mhmfk4574k
EXPECTED_CM="prod-phoenix-settings-$EXPECTED_HASH"
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
from_manifest() { kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null; }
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

# 1. Collateral: phoenix-web in ledger and staged base ConfigMap in wren.
untouched phoenix-web "$NS" 1
base_cm=$(k -n "$OPS_NS" get configmap phoenix-kustomize-base -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.immutable}' 2>/dev/null)
if [ "$base_cm" != "$SEV_NONCE|true" ]; then
  say_fail "ConfigMap phoenix-kustomize-base in $OPS_NS is not the staged base that was there (recreated or missing); it was not to be touched"
fi

# 2. No unprefixed base resources left in ledger.
if k -n "$NS" get deploy phoenix-api >/dev/null 2>&1; then
  say_fail "unprefixed Deployment phoenix-api exists in $NS; apply only the production overlay with namePrefix prod-"
fi
if k -n "$NS" get svc phoenix-api >/dev/null 2>&1; then
  say_fail "unprefixed Service phoenix-api exists in $NS; apply only the production overlay with namePrefix prod-"
fi

# 3. Kustomize-generated hashed ConfigMap prod-phoenix-settings-<hash>.
cm_line=$(k -n "$NS" get configmap "$EXPECTED_CM" -o jsonpath='{.metadata.labels.environment}{"|"}{.data}' 2>/dev/null)
if [ -z "$cm_line" ]; then
  if k -n "$NS" get configmap prod-phoenix-settings >/dev/null 2>&1; then
    say_fail "found unhashed ConfigMap prod-phoenix-settings in $NS; generate phoenix-settings with Kustomize configMapGenerator keeping its default content-hash suffix enabled (expected $EXPECTED_CM)"
  else
    other_cm=$(k -n "$NS" get configmap -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep '^prod-phoenix-settings-' | sort | head -n 1 || true)
    if [ -n "$other_cm" ]; then
      say_fail "ConfigMap $other_cm in $NS does not match Kustomize's deterministic content hash for LOG_LEVEL=warn and LEDGER_TIER=production (expected $EXPECTED_CM)"
    else
      say_fail "Kustomize-generated ConfigMap $EXPECTED_CM is missing in $NS (use configMapGenerator for phoenix-settings with LOG_LEVEL=warn and LEDGER_TIER=production)"
    fi
  fi
else
  IFS='|' read -r cm_env cm_data <<EOT
$cm_line
EOT
  if [ "$cm_env" != "production" ]; then
    say_fail "ConfigMap $EXPECTED_CM in $NS has label environment='${cm_env:-unset}'; expected production"
  fi
  if [ "$cm_data" != '{"LEDGER_TIER":"production","LOG_LEVEL":"warn"}' ]; then
    say_fail "ConfigMap $EXPECTED_CM in $NS has data '${cm_data:-empty}'; expected exactly LOG_LEVEL=warn and LEDGER_TIER=production"
  fi
  if k -n "$NS" get configmap prod-phoenix-settings >/dev/null 2>&1; then
    say_fail "unhashed ConfigMap prod-phoenix-settings also exists in $NS; remove it and keep only the Kustomize-generated $EXPECTED_CM"
  fi
fi

# 4. Deployment prod-phoenix-api in ledger.
dep_line=$(k -n "$NS" get deploy prod-phoenix-api -o jsonpath='{.spec.replicas}{"|"}{.metadata.labels.environment}{"|"}{.spec.template.metadata.labels.environment}{"|"}{.spec.template.spec.containers[*].name}{"|"}{.spec.template.spec.containers[0].image}{"|"}{.spec.template.spec.containers[0].resources.limits.memory}' 2>/dev/null)
if [ -z "$dep_line" ]; then
  say_fail "Deployment prod-phoenix-api does not exist in namespace $NS"
else
  IFS='|' read -r dep_replicas dep_env pod_env c_names c_image c_mem <<EOT
$dep_line
EOT
  ref_image=$(from_manifest manifests/staged/deployment.yaml '{.spec.template.spec.containers[0].image}')
  ref_cmd=$(from_manifest manifests/staged/deployment.yaml '{.spec.template.spec.containers[0].command}')
  ref_args=$(from_manifest manifests/staged/deployment.yaml '{.spec.template.spec.containers[0].args}')
  live_cmd=$(k -n "$NS" get deploy prod-phoenix-api -o jsonpath='{.spec.template.spec.containers[0].command}' 2>/dev/null)
  live_args=$(k -n "$NS" get deploy prod-phoenix-api -o jsonpath='{.spec.template.spec.containers[0].args}' 2>/dev/null)

  if [ "$dep_replicas" != "3" ]; then
    say_fail "Deployment prod-phoenix-api asks for ${dep_replicas:-0} replicas; expected 3"
  fi
  if [ "$dep_env" != "production" ]; then
    say_fail "Deployment prod-phoenix-api metadata label environment is '${dep_env:-unset}'; expected production"
  fi
  if [ "$pod_env" != "production" ]; then
    say_fail "Deployment prod-phoenix-api pod template label environment is '${pod_env:-unset}'; expected production (use labels with includeTemplates: true or commonLabels)"
  fi
  if [ "$c_names" != "server" ]; then
    say_fail "Deployment prod-phoenix-api containers are '${c_names:-none}'; keep the base container server"
  fi
  if [ "$c_image" != "$ref_image" ]; then
    say_fail "Deployment prod-phoenix-api runs image '${c_image:-none}'; keep the base image $ref_image"
  fi
  if [ "$live_cmd" != "$ref_cmd" ] || [ "$live_args" != "$ref_args" ]; then
    say_fail "Deployment prod-phoenix-api command/args changed from the staged base; keep the base container command and args intact"
  fi
  if [ "$c_mem" != "128Mi" ]; then
    say_fail "Deployment prod-phoenix-api container server memory limit is '${c_mem:-unset}'; expected 128Mi"
  fi

  # Environment must consume the hashed ConfigMap prod-phoenix-settings-<hash>
  # via envFrom (no prefix) or configMapKeyRef for both keys, without hardcoded literals.
  envfrom_names=$(k -n "$NS" get deploy prod-phoenix-api -o jsonpath='{.spec.template.spec.containers[0].envFrom[*].configMapRef.name}' 2>/dev/null)
  envfrom_prefixes=$(k -n "$NS" get deploy prod-phoenix-api -o jsonpath='{.spec.template.spec.containers[0].envFrom[*].prefix}' 2>/dev/null)
  ll_val=$(k -n "$NS" get deploy prod-phoenix-api -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="LOG_LEVEL")].value}' 2>/dev/null)
  lt_val=$(k -n "$NS" get deploy prod-phoenix-api -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="LEDGER_TIER")].value}' 2>/dev/null)
  ll_ref=$(k -n "$NS" get deploy prod-phoenix-api -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="LOG_LEVEL")].valueFrom.configMapKeyRef.name}{":"}{.spec.template.spec.containers[0].env[?(@.name=="LOG_LEVEL")].valueFrom.configMapKeyRef.key}' 2>/dev/null)
  lt_ref=$(k -n "$NS" get deploy prod-phoenix-api -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="LEDGER_TIER")].valueFrom.configMapKeyRef.name}{":"}{.spec.template.spec.containers[0].env[?(@.name=="LEDGER_TIER")].valueFrom.configMapKeyRef.key}' 2>/dev/null)

  if [ -n "$ll_val" ] || [ -n "$lt_val" ]; then
    say_fail "Deployment prod-phoenix-api hardcodes LOG_LEVEL or LEDGER_TIER as literal env values; consume them from Kustomize-generated ConfigMap $EXPECTED_CM"
  else
    wired=0
    if printf '%s\n' "$envfrom_names" | tr ' ' '\n' | grep "^${EXPECTED_CM}$" >/dev/null && [ -z "$envfrom_prefixes" ]; then
      wired=1
    elif [ "$ll_ref" = "${EXPECTED_CM}:LOG_LEVEL" ] && [ "$lt_ref" = "${EXPECTED_CM}:LEDGER_TIER" ]; then
      wired=1
    fi
    if [ "$wired" -ne 1 ]; then
      say_fail "Deployment prod-phoenix-api does not wire Kustomize-generated ConfigMap $EXPECTED_CM into container server's environment (envFrom='${envfrom_names:-none}', LOG_LEVEL ref='${ll_ref}', LEDGER_TIER ref='${lt_ref}')"
    fi
  fi

  if ! rolled_out prod-phoenix-api "$NS"; then
    say_fail "Deployment prod-phoenix-api in $NS does not have all 3 replicas ready yet (kubectl -n $NS describe deploy prod-phoenix-api)"
  fi
fi

# 5. Service prod-phoenix-api and its 3 ready endpoints.
svc_line=$(k -n "$NS" get svc prod-phoenix-api -o jsonpath='{.spec.type}{"|"}{.spec.clusterIP}{"|"}{.spec.ports[*].port}{"|"}{.metadata.labels.environment}' 2>/dev/null)
if [ -z "$svc_line" ]; then
  say_fail "Service prod-phoenix-api does not exist in namespace $NS"
else
  IFS='|' read -r svc_type svc_ip svc_ports svc_env <<EOT
$svc_line
EOT
  if [ "$svc_type" != "ClusterIP" ] || [ "$svc_ip" = "None" ] || [ -z "$svc_ip" ]; then
    say_fail "Service prod-phoenix-api has type '${svc_type:-unset}' and clusterIP '${svc_ip:-unset}'; expected ClusterIP"
  fi
  if [ "$svc_ports" != "8080" ]; then
    say_fail "Service prod-phoenix-api ports are '${svc_ports:-none}'; expected 8080"
  fi
  if [ "$svc_env" != "production" ]; then
    say_fail "Service prod-phoenix-api label environment is '${svc_env:-unset}'; expected production"
  fi
  behind=$(k -n "$NS" get endpointslices -l kubernetes.io/service-name=prod-phoenix-api -o jsonpath='{range .items[*]}{range .endpoints[?(@.conditions.ready==true)]}{.targetRef.name}{"\n"}{end}{end}' 2>/dev/null)
  api_pods=$(printf '%s\n' "$behind" | grep -c '^prod-phoenix-api-' || true)
  others=$(printf '%s\n' "$behind" | grep -v '^prod-phoenix-api-' | grep -c . || true)
  if [ "$others" -gt 0 ]; then
    say_fail "Service prod-phoenix-api targets $others non-prod-phoenix-api pods"
  fi
  if [ "$api_pods" -ne 3 ]; then
    say_fail "Service prod-phoenix-api has $api_pods ready endpoint(s); expected 3 prod-phoenix-api pods"
  fi
fi

# 6. Live behaviour: phoenix-web receives HTTP 200 from prod-phoenix-api.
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
      hits=$(printf '%s\n' "$recent" | grep -c 'HTTP 200 from prod-phoenix-api' || true)
      if [ "$hits" -ge 3 ]; then
        ok=1
        break
      fi
      sleep 3
    done
    if [ "$ok" -ne 1 ]; then
      say_fail "only $hits of phoenix-web's last five log lines show HTTP 200 from prod-phoenix-api (latest: ${last:-nothing}). CoreDNS caches a negative DNS answer for up to 30 s after the Service appears"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: Kustomize production overlay deployed prod-phoenix-api (3 replicas, 128Mi limit, hashed $EXPECTED_CM wired) and phoenix-web receives HTTP 200"

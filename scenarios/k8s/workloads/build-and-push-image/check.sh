#!/usr/bin/env bash
# Grades k8s/workloads/build-and-push-image. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes.
# Host script: bash 3.2, kubectl only, no jq.
#
# Rejects (reviewers can try them):
#   - running quay.io/curl/curl:8.22.0 with a pod command/args override instead
#     of building and pushing phoenix-banner:1.4.0
#   - pushing phoenix-banner:1.4.0 without USER 10001, ENV LEDGER_SERVICE=phoenix-banner,
#     or LABEL org.opencontainers.image.version=1.4.0
#   - overriding command or args on Deployment/phoenix-banner
#   - omitting runAsNonRoot, allowPrivilegeEscalation: false, or capabilities.drop: [ALL]
#   - editing or deleting wren-registry, phoenix-build-context, or phoenix-web
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR" || exit 2

NS=ledger
OPS_NS=wren
REGISTRY_URL="http://wren-registry.wren.svc.cluster.local:5000"
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# untouched DEPLOY NAMESPACE REPLICAS: the Deployment is the one setup deployed
# (nonce), has not been edited since (generation 2), and keeps its replicas.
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

# 1. Collateral: wren-registry, phoenix-build-context, and phoenix-web untouched.
untouched wren-registry "$OPS_NS" 1
reg_svc=$(k -n "$OPS_NS" get svc wren-registry -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.type}{"|"}{.spec.ports[0].port}{"|"}{.spec.ports[0].nodePort}' 2>/dev/null)
if [ "$reg_svc" != "$SEV_NONCE|NodePort|5000|30500" ]; then
  say_fail "Service wren-registry in $OPS_NS was modified or removed (got '${reg_svc:-missing}'); it was not to be touched"
fi

ctx_cm=$(k -n "$OPS_NS" get configmap phoenix-build-context -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.immutable}' 2>/dev/null)
if [ "$ctx_cm" != "$SEV_NONCE|true" ]; then
  say_fail "ConfigMap phoenix-build-context in $OPS_NS is not the staged context that was there (recreated or missing); it was not to be touched"
fi

untouched phoenix-web "$NS" 1
web_pod=$(live_pod phoenix-web "$NS")
if [ -z "$web_pod" ]; then
  say_fail "cannot find the single live phoenix-web pod in $NS"
fi

# 2. Registry verification (read-only HTTP queries via phoenix-web):
#    phoenix-banner:1.4.0 must exist in wren-registry with User 10001,
#    ENV LEDGER_SERVICE=phoenix-banner, LABEL org.opencontainers.image.version=1.4.0,
#    and an Entrypoint or Cmd.
if [ -n "$web_pod" ]; then
  tags_json=$(k -n "$NS" exec "$web_pod" -- curl -fsS --max-time 10 \
    "$REGISTRY_URL/v2/phoenix-banner/tags/list" 2>/dev/null || true)
  if ! printf '%s' "$tags_json" | grep '"1\.4\.0"' >/dev/null; then
    say_fail "image phoenix-banner:1.4.0 was not found in wren-registry ($REGISTRY_URL/v2/phoenix-banner/tags/list returned '${tags_json:-error}')"
  else
    manifest_json=$(k -n "$NS" exec "$web_pod" -- curl -fsS --max-time 10 \
      -H "Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json" \
      "$REGISTRY_URL/v2/phoenix-banner/manifests/1.4.0" 2>/dev/null | tr -d '\n' || true)
    cfg_digest=$(printf '%s' "$manifest_json" | sed -n 's/.*"config"[^{]*{[^}]*"digest"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    if [ -z "$cfg_digest" ] && printf '%s' "$manifest_json" | grep '"manifests"' >/dev/null; then
      child_digest=$(printf '%s' "$manifest_json" | sed -n 's/.*"manifests"[^{]*{[^}]*"digest"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
      if [ -n "$child_digest" ]; then
        manifest_json=$(k -n "$NS" exec "$web_pod" -- curl -fsS --max-time 10 \
          -H "Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json" \
          "$REGISTRY_URL/v2/phoenix-banner/manifests/$child_digest" 2>/dev/null | tr -d '\n' || true)
        cfg_digest=$(printf '%s' "$manifest_json" | sed -n 's/.*"config"[^{]*{[^}]*"digest"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
      fi
    fi

    if [ -z "$cfg_digest" ]; then
      say_fail "could not read OCI manifest config digest for phoenix-banner:1.4.0 from wren-registry"
    else
      cfg_json=$(k -n "$NS" exec "$web_pod" -- curl -fsS --max-time 10 \
        "$REGISTRY_URL/v2/phoenix-banner/blobs/$cfg_digest" 2>/dev/null | tr -d '\n' || true)
      if [ -z "$cfg_json" ]; then
        say_fail "could not read OCI config blob $cfg_digest for phoenix-banner:1.4.0 from wren-registry"
      else
        if ! printf '%s' "$cfg_json" | grep -E '"User"[[:space:]]*:[[:space:]]*"10001(:[0-9]+)?"' >/dev/null; then
          say_fail "image phoenix-banner:1.4.0 config does not set USER 10001"
        fi
        if ! printf '%s' "$cfg_json" | grep -E '"Env"[[:space:]]*:[[:space:]]*\[[^]]*"LEDGER_SERVICE=phoenix-banner"' >/dev/null; then
          say_fail "image phoenix-banner:1.4.0 config does not set ENV LEDGER_SERVICE=phoenix-banner"
        fi
        if ! printf '%s' "$cfg_json" | grep -E '"org\.opencontainers\.image\.version"[[:space:]]*:[[:space:]]*"1\.4\.0"' >/dev/null; then
          say_fail "image phoenix-banner:1.4.0 config does not set LABEL org.opencontainers.image.version=1.4.0"
        fi
        if ! printf '%s' "$cfg_json" | grep -E '"(Entrypoint|Cmd)"[[:space:]]*:[[:space:]]*\[[^]]*"[^"]+"' >/dev/null; then
          say_fail "image phoenix-banner:1.4.0 config does not define an ENTRYPOINT or CMD"
        fi
      fi
    fi
  fi
fi

# 3. Deployment phoenix-banner in ledger.
dep_line=$(k -n "$NS" get deploy phoenix-banner -o jsonpath='{.spec.replicas}{"|"}{.spec.template.spec.containers[*].name}{"|"}{.spec.template.spec.containers[0].image}{"|"}{.spec.template.spec.securityContext.runAsNonRoot}{"|"}{.spec.template.spec.containers[0].securityContext.runAsNonRoot}{"|"}{.spec.template.spec.containers[0].securityContext.allowPrivilegeEscalation}{"|"}{.spec.template.spec.containers[0].securityContext.capabilities.drop}' 2>/dev/null)
if [ -z "$dep_line" ]; then
  say_fail "Deployment phoenix-banner does not exist in namespace $NS"
else
  IFS='|' read -r dep_replicas c_names c_image pod_nonroot c_nonroot c_ape c_drop <<EOT
$dep_line
EOT
  c_cmd=$(k -n "$NS" get deploy phoenix-banner -o jsonpath='{.spec.template.spec.containers[0].command}' 2>/dev/null)
  c_args=$(k -n "$NS" get deploy phoenix-banner -o jsonpath='{.spec.template.spec.containers[0].args}' 2>/dev/null)

  if [ "$dep_replicas" != "1" ]; then
    say_fail "Deployment phoenix-banner asks for ${dep_replicas:-0} replicas; expected 1"
  fi
  c_count=$(printf '%s\n' "$c_names" | tr ' ' '\n' | grep -c . || true)
  if [ "$c_count" -ne 1 ]; then
    say_fail "Deployment phoenix-banner has $c_count container(s) ('${c_names:-none}'); expected 1"
  fi
  if ! printf '%s' "$c_image" | grep -E '^localhost:30500/phoenix-banner:1\.4\.0(@sha256:[0-9a-f]+)?$' >/dev/null; then
    say_fail "Deployment phoenix-banner runs image '${c_image:-none}'; expected localhost:30500/phoenix-banner:1.4.0"
  fi
  if [ -n "$c_cmd" ] || [ -n "$c_args" ]; then
    say_fail "Deployment phoenix-banner overrides container command/args (command='${c_cmd:-}', args='${c_args:-}'); rely on the image ENTRYPOINT/CMD instead"
  fi
  if [ "$c_nonroot" != "true" ] && [ "$pod_nonroot" != "true" ]; then
    say_fail "Deployment phoenix-banner does not set securityContext.runAsNonRoot: true"
  fi
  if [ "$c_ape" != "false" ]; then
    say_fail "Deployment phoenix-banner container does not set securityContext.allowPrivilegeEscalation: false"
  fi
  if ! printf '%s' "$c_drop" | grep 'ALL' >/dev/null; then
    say_fail "Deployment phoenix-banner container does not drop ALL capabilities (capabilities.drop='${c_drop:-none}')"
  fi

  if ! rolled_out phoenix-banner "$NS"; then
    say_fail "Deployment phoenix-banner in $NS is not ready yet (kubectl -n $NS describe deploy phoenix-banner)"
  else
    banner_pods=$(k -n "$NS" get pods -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep '^|phoenix-banner-' | cut -d'|' -f2)
    b_count=$(printf '%s\n' "$banner_pods" | grep -c . || true)
    if [ "$b_count" -ne 1 ]; then
      say_fail "expected 1 live phoenix-banner pod in $NS, found $b_count"
    else
      run_uid=$(k -n "$NS" exec "$banner_pods" -- cat /proc/1/status 2>/dev/null | awk '/^Uid:/ {print $2}' | tr -d '\r\n' || true)
      if [ "$run_uid" != "10001" ]; then
        say_fail "phoenix-banner pod $banner_pods runs as UID '${run_uid:-unknown}'; expected 10001"
      fi
    fi
  fi
fi

# 4. Service phoenix-banner in ledger and its ready endpoint.
svc_line=$(k -n "$NS" get svc phoenix-banner -o jsonpath='{.spec.type}{"|"}{.spec.clusterIP}{"|"}{.spec.ports[*].port}' 2>/dev/null)
if [ -z "$svc_line" ]; then
  say_fail "Service phoenix-banner does not exist in namespace $NS"
else
  IFS='|' read -r svc_type svc_ip svc_ports <<EOT
$svc_line
EOT
  if [ "$svc_type" != "ClusterIP" ] || [ "$svc_ip" = "None" ] || [ -z "$svc_ip" ]; then
    say_fail "Service phoenix-banner has type '${svc_type:-unset}' and clusterIP '${svc_ip:-unset}'; expected ClusterIP"
  fi
  if [ "$svc_ports" != "8080" ]; then
    say_fail "Service phoenix-banner ports are '${svc_ports:-none}'; expected 8080"
  fi
  behind=$(k -n "$NS" get endpointslices -l kubernetes.io/service-name=phoenix-banner -o jsonpath='{range .items[*]}{range .endpoints[?(@.conditions.ready==true)]}{.targetRef.name}{"\n"}{end}{end}' 2>/dev/null)
  banner_eps=$(printf '%s\n' "$behind" | grep -c '^phoenix-banner-' || true)
  other_eps=$(printf '%s\n' "$behind" | grep -v '^phoenix-banner-' | grep -c . || true)
  if [ "$other_eps" -gt 0 ]; then
    say_fail "Service phoenix-banner targets $other_eps non-phoenix-banner pod(s)"
  fi
  if [ "$banner_eps" -ne 1 ]; then
    say_fail "Service phoenix-banner has $banner_eps ready endpoint(s); expected 1 phoenix-banner pod"
  fi
fi

# 5. Live behaviour: phoenix-web receives HTTP 200 containing phoenix-banner and 1.4.0.
if [ "$fail" -eq 0 ] && [ -n "$web_pod" ]; then
  ok=0
  hits=0
  last=""
  for _ in $(seq 1 12); do
    recent=$(k -n "$NS" logs "$web_pod" --tail=5 2>/dev/null)
    last=$(printf '%s\n' "$recent" | tail -n 1)
    hits=$(printf '%s\n' "$recent" | grep -c -E 'HTTP 200 from phoenix-banner:.*phoenix-banner.*1\.4\.0' || true)
    if [ "$hits" -ge 3 ]; then
      ok=1
      break
    fi
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    say_fail "only $hits of phoenix-web's last five log lines show HTTP 200 with phoenix-banner and 1.4.0 (latest: ${last:-nothing}). CoreDNS caches a negative DNS answer for up to 30 s after the Service appears"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-banner:1.4.0 is pushed to wren-registry (UID 10001, ENV LEDGER_SERVICE=phoenix-banner, LABEL org.opencontainers.image.version=1.4.0), deployed hardened in ledger, and phoenix-web receives HTTP 200"

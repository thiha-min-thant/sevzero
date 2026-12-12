#!/usr/bin/env bash
# Grades k8s/networking/build-readiness-gate. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; runs on the host with kubectl
# only, written for bash 3.2.
#
# Rejects:
#   - missing readinessProbe or wrong path/port (must be HTTP GET /ready on
#     8080 or named port http)
#   - deleting and recreating Deployment phoenix-api or Service phoenix-api
#   - modifying container image, command, args, or replica count
#   - rollout incomplete, terminating pods, or unready endpoints in
#     EndpointSlice
#   - /ready not returning HTTP 200 on the live pods
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR" || exit 1

NS=ledger
k() { kubectl --request-timeout=20s "$@"; }
from_manifest() { kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
hash_uid() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$1" "$SEV_NONCE" | sha256sum)
  else
    digest=$(printf '%s:%s' "$1" "$SEV_NONCE" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}

# 1. Collateral: Deployment and Service identities, replica count, image, and
#    command must match the original manifest.
ns_hashes=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/api-deploy-uid-hash}{"|"}{.metadata.annotations.ledger\.internal/api-svc-uid-hash}' 2>/dev/null || true)
IFS='|' read -r want_deploy_hash want_svc_hash <<EOT
$ns_hashes
EOT

deploy_line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.uid}{"|"}{.spec.replicas}{"|"}{.status.updatedReplicas}{"|"}{.status.readyReplicas}{"|"}{.status.availableReplicas}' 2>/dev/null || true)
if [ -z "$deploy_line" ]; then
  say_fail "Deployment phoenix-api is missing in namespace $NS"
  exit 1
fi
IFS='|' read -r deploy_uid deploy_reps deploy_updated deploy_ready deploy_avail <<EOT
$deploy_line
EOT
if [ -z "$want_deploy_hash" ] || [ "$(hash_uid "$deploy_uid")" != "$want_deploy_hash" ]; then
  say_fail "Deployment phoenix-api was deleted and recreated; edit it in place"
fi
if [ "$deploy_reps" != "2" ]; then
  say_fail "Deployment phoenix-api replicas is ${deploy_reps:-0}; keep 2 replicas"
fi

live_image=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.spec.template.spec.containers[?(@.name=="api")].image}' 2>/dev/null || true)
ref_image=$(from_manifest manifests/10-phoenix-api.yaml '{.spec.template.spec.containers[0].image}')
if [ "$live_image" != "$ref_image" ]; then
  say_fail "container api image changed (got '${live_image:-none}', expected '$ref_image')"
fi

live_cmd=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.spec.template.spec.containers[?(@.name=="api")].command[2]}' 2>/dev/null || true)
ref_cmd=$(from_manifest manifests/10-phoenix-api.yaml '{.spec.template.spec.containers[0].command[2]}')
if [ "$live_cmd" != "$ref_cmd" ]; then
  say_fail "container api command was modified; leave the container command intact"
fi

svc_line=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.uid}{"|"}{.spec.type}{"|"}{.spec.selector}{"|"}{range .spec.ports[*]}{.protocol}/{.port}/{.targetPort},{end}' 2>/dev/null || true)
IFS='|' read -r svc_uid svc_type svc_sel svc_ports <<EOT
$svc_line
EOT
if [ -z "$want_svc_hash" ] || [ -z "$svc_uid" ] || [ "$(hash_uid "$svc_uid")" != "$want_svc_hash" ]; then
  say_fail "Service phoenix-api was deleted and recreated; leave it untouched"
elif [ "$svc_type" != "ClusterIP" ] || [ "$svc_sel" != '{"app":"phoenix-api"}' ]; then
  say_fail "Service phoenix-api type or selector was modified; leave it untouched"
else
  case "$svc_ports" in
    'TCP/8080/8080,'|'TCP/8080/http,') ;;
    *) say_fail "Service phoenix-api ports were modified ($svc_ports); leave it untouched" ;;
  esac
fi

# 2. ReadinessProbe spec on container api: HTTP GET /ready on port 8080 or http.
probe_line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.spec.template.spec.containers[?(@.name=="api")].readinessProbe.httpGet.path}{"|"}{.spec.template.spec.containers[?(@.name=="api")].readinessProbe.httpGet.port}' 2>/dev/null || true)
IFS='|' read -r probe_path probe_port <<EOT
$probe_line
EOT
if [ "$probe_path" != "/ready" ]; then
  say_fail "container api readinessProbe.httpGet.path is '${probe_path:-unset}'; set it to /ready"
fi
case "$probe_port" in
  8080|http) ;;
  *) say_fail "container api readinessProbe.httpGet.port is '${probe_port:-unset}'; set it to 8080 (or http)" ;;
esac

# 3. Rollout complete and pods healthy (2 Running/Ready pods, no terminating pods).
if [ "${deploy_updated:-0}" != "2" ] || [ "${deploy_ready:-0}" != "2" ] || [ "${deploy_avail:-0}" != "2" ]; then
  say_fail "Deployment phoenix-api rollout is not complete (updated=${deploy_updated:-0}, ready=${deploy_ready:-0}, available=${deploy_avail:-0}; expected 2)"
fi

pod_lines=$(k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"|"}{.status.phase}{"|"}{.status.conditions[?(@.type=="Ready")].status}{"|"}{.status.podIP}{"|"}{.spec.containers[?(@.name=="api")].readinessProbe.httpGet.path}{"\n"}{end}' 2>/dev/null || true)
ready_pod_ips=""
pod_count=0
terminating_count=0
first_pod=""
while IFS='|' read -r p_del p_name p_phase p_rdy p_ip p_probe; do
  [ -n "$p_name" ] || continue
  if [ -n "$p_del" ]; then
    terminating_count=$(( terminating_count + 1 ))
    continue
  fi
  pod_count=$(( pod_count + 1 ))
  if [ -z "$first_pod" ]; then first_pod=$p_name; fi
  if [ "$p_phase" != "Running" ] || [ "$p_rdy" != "True" ]; then
    say_fail "pod $p_name is not Running and Ready (phase=${p_phase:-none}, ready=${p_rdy:-none})"
  fi
  if [ "$p_probe" != "/ready" ]; then
    say_fail "running pod $p_name does not carry the /ready readinessProbe yet (wait for rollout)"
  fi
  if [ -n "$p_ip" ]; then
    ready_pod_ips="${ready_pod_ips}${p_ip}
"
  fi
done <<EOT
$pod_lines
EOT

if [ "$terminating_count" -gt 0 ]; then
  say_fail "$terminating_count phoenix-api pod(s) still terminating; wait for rollout to settle"
fi
if [ "$pod_count" -ne 2 ]; then
  say_fail "expected 2 active phoenix-api pods, found $pod_count"
fi

# 4. EndpointSlice lists only the 2 ready phoenix-api pods (all ready=true).
es_lines=$(k -n "$NS" get endpointslices -l kubernetes.io/service-name=phoenix-api \
  -o jsonpath='{range .items[*]}{range .endpoints[*]}{.addresses[0]}{"|"}{.conditions.ready}{"\n"}{end}{end}' 2>/dev/null || true)
es_ready_ips=""
es_unready=0
es_total=0
while IFS='|' read -r ep_ip ep_rdy; do
  [ -n "$ep_ip" ] || continue
  es_total=$(( es_total + 1 ))
  if [ "$ep_rdy" = "true" ]; then
    es_ready_ips="${es_ready_ips}${ep_ip}
"
  else
    es_unready=$(( es_unready + 1 ))
  fi
done <<EOT
$es_lines
EOT

if [ "$es_unready" -gt 0 ]; then
  say_fail "EndpointSlice for phoenix-api contains $es_unready unready endpoint(s)"
fi
if [ "$es_total" -ne 2 ]; then
  say_fail "EndpointSlice for phoenix-api lists $es_total endpoint(s); expected 2 ready endpoints"
else
  sorted_pods=$(printf '%s' "$ready_pod_ips" | awk 'NF' | sort)
  sorted_es=$(printf '%s' "$es_ready_ips" | awk 'NF' | sort)
  if [ "$sorted_pods" != "$sorted_es" ]; then
    say_fail "EndpointSlice ready addresses do not match the Running/Ready phoenix-api pod IPs"
  fi
fi

# 5. Live behaviour: HTTP GET /ready on port 8080 returns 200 via the Service.
if [ "$fail" -eq 0 ] && [ -n "$first_pod" ]; then
  http_code=$(k -n "$NS" exec "$first_pod" -- curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://phoenix-api.ledger.svc.cluster.local:8080/ready 2>/dev/null || true)
  if [ "$http_code" != "200" ]; then
    say_fail "HTTP GET http://phoenix-api.ledger.svc.cluster.local:8080/ready returned '${http_code:-empty}', expected 200"
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: Deployment phoenix-api has HTTP readinessProbe on /ready:8080, rollout is Ready, and EndpointSlice lists only the 2 ready pods"

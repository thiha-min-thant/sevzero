#!/usr/bin/env bash
# Reference solution for k8s/workloads/install-with-helm: extract the staged
# Helm chart from wren/phoenix-helm-chart into a temporary directory, install
# release phoenix-release into namespace ledger with isolated HELM_* paths and
# the required value overrides, and wait for HTTP 200 in phoenix-web logs.
# Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
command -v helm >/dev/null 2>&1 || { echo "solution: helm binary not found on PATH" >&2; exit 1; }

NS=ledger
OPS_NS=wren

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/chart/templates" "$tmp/helm-cache" "$tmp/helm-config" "$tmp/helm-data"

export HELM_CACHE_HOME="$tmp/helm-cache"
export HELM_CONFIG_HOME="$tmp/helm-config"
export HELM_DATA_HOME="$tmp/helm-data"

kubectl --request-timeout=60s -n "$OPS_NS" get configmap phoenix-helm-chart \
  -o jsonpath='{.data.Chart\.yaml}' > "$tmp/chart/Chart.yaml"
kubectl --request-timeout=60s -n "$OPS_NS" get configmap phoenix-helm-chart \
  -o jsonpath='{.data.values\.yaml}' > "$tmp/chart/values.yaml"
for tpl in deployment.yaml service.yaml configmap.yaml serviceaccount.yaml legacy-job.yaml; do
  key="templates_${tpl//./\\.}"
  kubectl --request-timeout=60s -n "$OPS_NS" get configmap phoenix-helm-chart \
    -o "jsonpath={.data.${key}}" > "$tmp/chart/templates/$tpl"
done

helm install phoenix-release "$tmp/chart" \
  --namespace "$NS" \
  --set replicaCount=2 \
  --set service.port=8080 \
  --set config.logLevel=warn \
  --set serviceAccount.create=true \
  --set serviceAccount.name=phoenix-release-sa \
  --set legacyHook.enabled=false

kubectl -n "$NS" rollout status deploy/phoenix-release-api --timeout=120s

# CoreDNS caches negative answers for up to 30 s before phoenix-release-api existed.
for _ in $(seq 1 25); do
  hits=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=5 2>/dev/null \
    | grep -c 'HTTP 200 from phoenix-release-api' || true)
  if [ "$hits" -ge 3 ]; then
    exit 0
  fi
  sleep 2
done

echo "solution: phoenix-web did not log HTTP 200 from phoenix-release-api" >&2
kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=10 >&2 || true
kubectl --request-timeout=20s -n "$NS" get deploy,svc,cm,sa,jobs,secrets >&2 || true
exit 1

#!/usr/bin/env bash
# Reference solution for k8s/workloads/kustomize-prod-overlay: extract the
# staged Kustomize base from wren/phoenix-kustomize-base, write a production
# overlay with namespace, namePrefix, labels, replicas, memory limit patch and
# hashed configMapGenerator, apply with kubectl apply -k, and wait for HTTP 200.
# Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger
OPS_NS=wren

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/base" "$tmp/overlays/prod"

kubectl --request-timeout=60s -n "$OPS_NS" get configmap phoenix-kustomize-base \
  -o jsonpath='{.data.kustomization\.yaml}' > "$tmp/base/kustomization.yaml"
kubectl --request-timeout=60s -n "$OPS_NS" get configmap phoenix-kustomize-base \
  -o jsonpath='{.data.deployment\.yaml}' > "$tmp/base/deployment.yaml"
kubectl --request-timeout=60s -n "$OPS_NS" get configmap phoenix-kustomize-base \
  -o jsonpath='{.data.service\.yaml}' > "$tmp/base/service.yaml"

cat > "$tmp/overlays/prod/kustomization.yaml" <<'EOF'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: ledger
namePrefix: prod-
labels:
  - pairs:
      environment: production
    includeTemplates: true
resources:
  - ../../base
replicas:
  - name: phoenix-api
    count: 3
configMapGenerator:
  - name: phoenix-settings
    literals:
      - LOG_LEVEL=warn
      - LEDGER_TIER=production
patches:
  - target:
      kind: Deployment
      name: phoenix-api
    patch: |-
      apiVersion: apps/v1
      kind: Deployment
      metadata:
        name: phoenix-api
      spec:
        template:
          spec:
            containers:
              - name: server
                envFrom:
                  - configMapRef:
                      name: phoenix-settings
                resources:
                  limits:
                    memory: 128Mi
EOF

kubectl --request-timeout=60s apply -k "$tmp/overlays/prod"
kubectl -n "$NS" rollout status deploy/prod-phoenix-api --timeout=120s

# CoreDNS caches negative answers for up to 30 s before prod-phoenix-api existed.
for _ in $(seq 1 25); do
  hits=$(kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=5 2>/dev/null \
    | grep -c 'HTTP 200 from prod-phoenix-api' || true)
  if [ "$hits" -ge 3 ]; then
    exit 0
  fi
  sleep 2
done

echo "solution: phoenix-web did not log HTTP 200 from prod-phoenix-api" >&2
kubectl --request-timeout=20s -n "$NS" logs deploy/phoenix-web --tail=10 >&2 || true
kubectl --request-timeout=20s -n "$NS" get deploy,svc,cm,pods >&2 || true
exit 1

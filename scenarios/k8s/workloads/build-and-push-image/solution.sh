#!/usr/bin/env bash
# Reference solution for k8s/workloads/build-and-push-image. Used only by
# `sev validate`. Host script: bash 3.2, kubectl only.
#
# Provenance:
#   Builder image: gcr.io/kaniko-project/executor:v1.23.2@sha256:9e69fd4330ec887829c780f5126dd80edc663df6def362cd22e79bcdf00ac53f
#   Upstream: https://github.com/GoogleContainerTools/kaniko (v1.23.2)
#   Platforms: multi-arch OCI index (linux/amd64, linux/arm64, ...)
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"

NS=ledger
OPS_NS=wren
KANIKO_IMAGE="gcr.io/kaniko-project/executor:v1.23.2@sha256:9e69fd4330ec887829c780f5126dd80edc663df6def362cd22e79bcdf00ac53f"

workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT

# Read banner.sh from the immutable staged build context without modifying it.
kubectl -n "$OPS_NS" get configmap phoenix-build-context -o jsonpath='{.data.banner\.sh}' >"$workdir/banner.sh"

cat >"$workdir/Dockerfile" <<'EOF'
FROM quay.io/curl/curl:8.22.0
ENV LEDGER_SERVICE=phoenix-banner
LABEL org.opencontainers.image.version=1.4.0
COPY --chmod=755 banner.sh /usr/local/bin/banner.sh
USER 10001
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/banner.sh"]
EOF

kubectl -n "$OPS_NS" create configmap phoenix-build-work \
  --from-file=Dockerfile="$workdir/Dockerfile" \
  --from-file=banner.sh="$workdir/banner.sh" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

kubectl -n "$OPS_NS" delete job phoenix-banner-build --ignore-not-found >/dev/null
kubectl -n "$OPS_NS" apply -f - <<EOF >/dev/null
apiVersion: batch/v1
kind: Job
metadata:
  name: phoenix-banner-build
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: kaniko
          image: $KANIKO_IMAGE
          args:
            - --context=dir:///workspace
            - --dockerfile=/workspace/Dockerfile
            - --destination=wren-registry.wren.svc.cluster.local:5000/phoenix-banner:1.4.0
            - --insecure
            - --skip-tls-verify
          volumeMounts:
            - name: context
              mountPath: /workspace/Dockerfile
              subPath: Dockerfile
              readOnly: true
            - name: context
              mountPath: /workspace/banner.sh
              subPath: banner.sh
              readOnly: true
      volumes:
        - name: context
          configMap:
            name: phoenix-build-work
EOF

kubectl -n "$OPS_NS" wait --for=condition=complete job/phoenix-banner-build --timeout=120s >/dev/null

kubectl -n "$NS" apply -f - <<'EOF' >/dev/null
apiVersion: apps/v1
kind: Deployment
metadata:
  name: phoenix-banner
spec:
  replicas: 1
  selector:
    matchLabels:
      app: phoenix-banner
  template:
    metadata:
      labels:
        app: phoenix-banner
    spec:
      containers:
        - name: banner
          image: localhost:30500/phoenix-banner:1.4.0
          imagePullPolicy: Always
          ports:
            - containerPort: 8080
          securityContext:
            runAsNonRoot: true
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
---
apiVersion: v1
kind: Service
metadata:
  name: phoenix-banner
spec:
  type: ClusterIP
  selector:
    app: phoenix-banner
  ports:
    - port: 8080
      targetPort: 8080
EOF

kubectl -n "$NS" rollout status deploy/phoenix-banner --timeout=60s >/dev/null

# Wait for CoreDNS negative cache to expire and phoenix-web to log HTTP 200.
web_pod=$(kubectl -n "$NS" get pods -l app=phoenix-web -o jsonpath='{.items[0].metadata.name}')
for _ in $(seq 1 20); do
  hits=$(kubectl -n "$NS" logs "$web_pod" --tail=5 2>/dev/null | grep -c -E 'HTTP 200 from phoenix-banner:.*phoenix-banner.*1\.4\.0' || true)
  if [ "$hits" -ge 3 ]; then
    exit 0
  fi
  sleep 3
done
echo "solution: phoenix-web did not log HTTP 200 from phoenix-banner in time" >&2
exit 1

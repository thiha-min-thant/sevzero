#!/usr/bin/env bash
# Reference solution for linux/supply-chain/harden-release-artifacts.
# Used only by sev validate.
set -euo pipefail

REL=/srv/ledger/release

cat > "$REL/Dockerfile" <<'EOF'
FROM debian:13-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates \
 && rm -rf /var/lib/apt/lists/*

RUN useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin phoenix
COPY --chmod=0755 phoenix-api /usr/local/bin/phoenix-api

USER phoenix
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/phoenix-api"]
EOF
chmod 0644 "$REL/Dockerfile"

cat > "$REL/deployment.yaml" <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: phoenix-api
  namespace: ledger
  labels:
    app: phoenix-api
spec:
  replicas: 2
  selector:
    matchLabels:
      app: phoenix-api
  template:
    metadata:
      labels:
        app: phoenix-api
    spec:
      automountServiceAccountToken: false
      hostNetwork: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 10001
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: phoenix-api
          image: registry.ledger.internal/phoenix-api:1.4.2
          imagePullPolicy: IfNotPresent
          ports:
            - containerPort: 8080
          resources:
            requests:
              cpu: 100m
              memory: 128Mi
            limits:
              cpu: 500m
              memory: 256Mi
          securityContext:
            privileged: false
            allowPrivilegeEscalation: false
            runAsNonRoot: true
            runAsUser: 10001
            readOnlyRootFilesystem: true
            capabilities:
              drop:
                - ALL
EOF
chmod 0644 "$REL/deployment.yaml"

cache=$(mktemp -d)
trap 'rm -rf "$cache"' EXIT
/usr/local/bin/trivy config --skip-check-update --cache-dir "$cache" \
  --severity HIGH,CRITICAL --exit-code 1 "$REL" >/dev/null

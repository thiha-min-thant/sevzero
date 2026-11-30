#!/usr/bin/env bash
# Reference solution for k8s/supply-chain/only-known-registries. Used only by
# sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: ledger-image-registries
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["pods"]
  validations:
    - expression: >-
        object.spec.containers.all(c,
        c.image.startsWith('registry.k8s.io/') || c.image.startsWith('quay.io/curl/'))
      message: "containers in ledger run images from registry.k8s.io/ or quay.io/curl/ only"
    - expression: >-
        !has(object.spec.initContainers) || object.spec.initContainers.all(c,
        c.image.startsWith('registry.k8s.io/') || c.image.startsWith('quay.io/curl/'))
      message: "init containers in ledger run images from registry.k8s.io/ or quay.io/curl/ only"
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: ledger-image-registries
spec:
  policyName: ledger-image-registries
  validationActions: ["Deny"]
  matchResources:
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: ledger
EOF

# A new policy takes a few seconds to come into force.
for _ in $(seq 1 30); do
  if ! kubectl --request-timeout=20s -n "$NS" run "sev-solution-$RANDOM" --image=docker.io/library/busybox:1.37 --restart=Never --dry-run=server >/dev/null 2>&1; then
    exit 0
  fi
  sleep 2
done
echo "solution: the policy never came into force" >&2
kubectl --request-timeout=20s get validatingadmissionpolicy ledger-image-registries -o yaml >&2 || true
exit 1

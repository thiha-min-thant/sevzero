#!/usr/bin/env bash
# Reference solution for k8s/security/sandboxed-runtime-class. Used only by
# sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

kubectl --request-timeout=60s apply -f - <<'EOF'
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata:
  name: wren-sandbox
handler: wren-sandbox
scheduling:
  nodeSelector:
    runtime: sandboxed
  tolerations:
    - key: runtime
      operator: Equal
      value: sandboxed
      effect: NoSchedule
EOF

kubectl --request-timeout=60s -n "$NS" patch deploy phoenix-untrusted --type strategic \
  -p '{"spec":{"template":{"spec":{"runtimeClassName":"wren-sandbox"}}}}' >/dev/null

kubectl --request-timeout=60s -n "$NS" rollout status deploy/phoenix-untrusted --timeout=120s >/dev/null

for _ in $(seq 1 30); do
  pods=$(kubectl --request-timeout=20s -n "$NS" get pods -l app=phoenix-untrusted \
    -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | grep '^|' | cut -d'|' -f2 || true)
  if [ "$(printf '%s\n' "$pods" | grep -c .)" -eq 1 ]; then
    node=$(kubectl --request-timeout=20s -n "$NS" get pod "$pods" -o jsonpath='{.spec.nodeName}' 2>/dev/null || true)
    case "$node" in
      *-worker2)
        if kubectl --request-timeout=20s -n "$NS" logs "$pods" --tail=1 2>/dev/null | grep "phoenix-untrusted: running on $node" >/dev/null; then
          exit 0
        fi ;;
    esac
  fi
  sleep 2
done
echo "solution: phoenix-untrusted did not settle on -worker2" >&2
kubectl --request-timeout=20s -n "$NS" get pods -l app=phoenix-untrusted -o wide >&2 || true
exit 1

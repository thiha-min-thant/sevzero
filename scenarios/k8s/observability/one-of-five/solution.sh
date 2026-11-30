#!/usr/bin/env bash
# Reference fix for k8s/observability/one-of-five: ask Hubble who opens the
# dropped connections, delete that pod. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

# hubble ARGS...: the Hubble CLI in the agent's image, on the agent's socket.
hubble() {
  kubectl --request-timeout=30s -n kube-system exec ds/cilium -c cilium-agent -- hubble "$@"
}

# The source pod of the dropped connections, from the JSON form of the flows.
flows=$(hubble observe --verdict DROPPED --to-port 9090 --last 100 -o jsonpb 2>/dev/null || true)
odd=$(printf '%s\n' "$flows" | grep -o '"source":{[^}]*"pod_name":"[^"]*"' | sed 's/.*"pod_name":"//; s/"$//' \
  | sort | uniq -c | sort -rn | head -n 1 | awk '{ print $2 }' || true)
if [ -z "$odd" ]; then
  echo "solution: could not read the source pod from Hubble; flows were:" >&2
  printf '%s\n' "$flows" | head -n 3 >&2 || true
  hubble observe --verdict DROPPED --to-port 9090 --last 5 >&2 || true
  exit 1
fi
echo "solution: $odd opens the dropped connections"
kubectl --request-timeout=60s -n "$NS" delete pod "$odd" --timeout=90s
kubectl -n "$NS" rollout status deploy/wren-agent --timeout=120s
# Let the last drops age out of the window check.sh looks at.
sleep 12

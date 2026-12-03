#!/usr/bin/env bash
# Reference fix for k8s/networking/packet-path-debug: launches a temporary
# node debug pod (kubectl debug node/<node> --profile=sysadmin), inspects the
# node's filter FORWARD chain, deletes only the stray wren-maint-drop rule,
# deletes the debug pod, and waits for phoenix-web to recover. Used only by
# sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger
k() { kubectl --request-timeout=60s "$@"; }

NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}')
[ -n "$NODE" ] || { echo "solution: could not read node name" >&2; exit 1; }

# Run a temporary sysadmin node debug pod non-interactively (solution.sh reads
# its own script from stdin), delete only the single wren-maint-drop rule in
# filter FORWARD, and wait for it to finish.
# shellcheck disable=SC2016
dbg_out=$(k -n kube-system debug "node/$NODE" \
  --profile=sysadmin \
  --image=registry.k8s.io/e2e-test-images/agnhost:2.57 \
  --attach=false \
  -- chroot /host sh -c '
    set -e
    rule=$(iptables-save -t filter | awk "/^-A FORWARD / && /wren-maint-drop/ { sub(/^-A /, \"-D \"); print; exit }")
    [ -n "$rule" ] || { echo "wren-maint-drop rule not found in filter FORWARD" >&2; exit 1; }
    eval "iptables -t filter $rule"
    echo "deleted: $rule"
  ' </dev/null)

dbg_pod=$(printf '%s\n' "$dbg_out" | awk '/Creating debugging pod / { print $4; exit }')
[ -n "$dbg_pod" ] || { echo "solution: could not determine debug pod name from: $dbg_out" >&2; exit 1; }

phase=""
for _ in $(seq 1 30); do
  phase=$(k -n kube-system get pod "$dbg_pod" -o jsonpath='{.status.phase}' 2>/dev/null) || true
  case "$phase" in Succeeded|Failed) break ;; esac
  sleep 2
done
dbg_logs=$(k -n kube-system logs "$dbg_pod" 2>/dev/null || true)
k -n kube-system delete pod "$dbg_pod" --wait=true >/dev/null
if [ "$phase" != "Succeeded" ]; then
  echo "solution: debug pod $dbg_pod did not succeed (phase=${phase:-unknown}): $dbg_logs" >&2
  exit 1
fi

for _ in $(seq 1 20); do
  if k -n "$NS" logs deploy/phoenix-web --tail=2 2>/dev/null | grep 'api=ok archive=ok' >/dev/null; then
    exit 0
  fi
  sleep 2
done
echo "solution: phoenix-web did not log api=ok archive=ok in time" >&2
exit 1

#!/usr/bin/env bash
# Reference solution for k8s/networking/preserve-client-ip. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger
k() { kubectl --request-timeout=60s "$@"; }

k -n "$NS" patch svc phoenix-api --type=merge -p '{"spec":{"externalTrafficPolicy":"Local"}}'

# Wait until kube-proxy has updated both workers and wren-probe has five
# consecutive calls showing the preserved IP on the worker running phoenix-api
# and unreachable on the empty worker.
api_node=$(k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{.items[0].spec.nodeName}')
workers=$(k get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort)
other_node=$(printf '%s\n' "$workers" | grep -v "^${api_node}$" | head -n 1 || true)
probe_ip=$(k -n "$NS" get pods -l app=wren-probe -o jsonpath='{.items[0].status.hostIP}')

field_of() {
  local line=$1 key=$2 tok
  for tok in $line; do
    case "$tok" in
      "${key}="*) printf '%s\n' "${tok#*=}"; return 0 ;;
    esac
  done
  return 0
}

for _ in $(seq 1 25); do
  tail_logs=$(k -n "$NS" logs deploy/wren-probe --tail=5 2>/dev/null || true)
  good=0
  total=0
  while IFS= read -r l; do
    [ -n "$l" ] || continue
    total=$(( total + 1 ))
    if [ "$(field_of "$l" from)" = "$probe_ip" ] \
      && [ "$(field_of "$l" "$api_node")" = "$probe_ip" ] \
      && [ "$(field_of "$l" "$other_node")" = "unreachable" ]; then
      good=$(( good + 1 ))
    fi
  done <<EOT
$tail_logs
EOT
  if [ "$total" -eq 5 ] && [ "$good" -eq 5 ]; then
    exit 0
  fi
  sleep 3
done

echo "solution: wren-probe did not observe preserved client IP on $api_node and unreachable on $other_node" >&2
k -n "$NS" logs deploy/wren-probe --tail=5 >&2 || true
exit 1

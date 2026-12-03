#!/usr/bin/env bash
# Reference capture for k8s/workloads/debug-a-pod: attach an ephemeral debug
# container targeting container worker on the running phoenix-worker pod,
# read /proc/1/root/var/run/ledger/receipt.txt, and print the flag as the
# last line. Used only by sev validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger

pod=$(kubectl --request-timeout=20s -n "$NS" get pods -l app=phoenix-worker \
  --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')
if [ -z "$pod" ]; then
  echo "solution: no running phoenix-worker pod found" >&2
  exit 1
fi

# Run non-interactively (--attach=false) since solution.sh runs over stdin;
# then wait for the ephemeral container to terminate and read its log.
before=$(kubectl --request-timeout=20s -n "$NS" get pod "$pod" \
  -o jsonpath='{.spec.ephemeralContainers[*].name}' 2>/dev/null || true)
kubectl --request-timeout=60s -n "$NS" debug "$pod" \
  --target=worker \
  --image=quay.io/curl/curl:8.22.0 \
  --attach=false \
  -- /bin/sh -c 'cat /proc/1/root/var/run/ledger/receipt.txt' >/dev/null </dev/null

# Find the newly attached ephemeral container name.
dbg=""
after=$(kubectl --request-timeout=20s -n "$NS" get pod "$pod" \
  -o jsonpath='{.spec.ephemeralContainers[*].name}' 2>/dev/null || true)
for name in $after; do
  case " $before " in
    *" $name "*) ;;
    *) dbg=$name ;;
  esac
done
if [ -z "$dbg" ]; then
  echo "solution: could not find attached ephemeral container on $pod" >&2
  exit 1
fi

flag=""
for _ in $(seq 1 30); do
  out=$(kubectl --request-timeout=20s -n "$NS" logs "$pod" -c "$dbg" 2>/dev/null || true)
  if printf '%s\n' "$out" | grep -E '^sev\{[0-9a-f]{16}\}$' >/dev/null; then
    flag=$(printf '%s\n' "$out" | grep -E '^sev\{[0-9a-f]{16}\}$' | tail -n 1)
    break
  fi
  sleep 2
done
if [ -z "$flag" ]; then
  echo "solution: ephemeral container $dbg did not print the flag" >&2
  kubectl --request-timeout=20s -n "$NS" describe pod "$pod" >&2 || true
  kubectl --request-timeout=20s -n "$NS" logs "$pod" -c "$dbg" >&2 || true
  exit 1
fi
echo "$flag"

#!/usr/bin/env bash
# Reference fix, through chaoskube's own interface and plain RBAC: the
# cluster-wide binding becomes a Role and RoleBinding in gameday with the same
# rules, and chaoskube is told to consider only gameday (--namespaces) and to
# make its API calls there (--client-namespace-scope), so it needs nothing
# outside its namespace. Then prove that the canary is still being killed and
# that the phoenix-api pods are not. The ledger Deployments are not touched.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
k() { kubectl --request-timeout=20s "$@"; }

# 1. Permissions: the same rules, inside gameday only.
k delete clusterrolebinding chaoskube --timeout=30s --ignore-not-found
k apply -f - <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: chaoskube
  namespace: gameday
rules:
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["list", "delete"]
  - apiGroups: [""]
    resources: ["events"]
    verbs: ["create"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: chaoskube
  namespace: gameday
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: chaoskube
subjects:
  - kind: ServiceAccount
    name: chaoskube
    namespace: gameday
EOF

# 2. The flags: --namespaces keeps the victims in gameday, and
#    --client-namespace-scope makes every API call namespaced, so the Role
#    above is all it needs. The patch rolls out a new pod.
k -n gameday patch deploy chaoskube --type=json -p='[
  {"op": "add", "path": "/spec/template/spec/containers/0/args/-", "value": "--namespaces=gameday"},
  {"op": "add", "path": "/spec/template/spec/containers/0/args/-", "value": "--client-namespace-scope=gameday"}
]'
kubectl -n gameday rollout status deploy/chaoskube --timeout=50s

# 3. The new pod picks a victim at start and then every 10 s; its log must
#    name a canary pod in gameday (the only candidates left). Up to 36 s.
newest=$(k -n gameday get pods -l app=chaoskube --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].metadata.name}' 2>/dev/null || true)
if [ -z "$newest" ]; then
  echo "solution: no chaoskube pod found in gameday after the rollout" >&2
  k -n gameday get deploy,pods >&2 || true
  exit 1
fi
killed=0
for _ in $(seq 1 12); do
  if k -n gameday logs "$newest" --since=60s 2>/dev/null | grep 'terminating pod' | grep -E ' namespace=gameday( |$)' >/dev/null; then
    killed=1
    break
  fi
  sleep 3
done
if [ "$killed" -ne 1 ]; then
  echo "solution: chaoskube did not kill a canary pod after the fix" >&2
  k -n gameday logs "$newest" --tail=20 >&2 || true
  exit 1
fi

# 4. 45 s of unchanged phoenix-api pods (ignoring any pod still draining from a
#    kill before the fix), then all Ready.
snapshot() {
  k -n ledger get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.metadata.uid}{" "}{.metadata.deletionTimestamp}{"\n"}{end}' 2>/dev/null \
    | awk 'NF == 1 { print $1 }' | sort | tr '\n' ' '
}
before=$(snapshot || true)
sleep 45
after=$(snapshot || true)
if [ -z "$before" ] || [ "$before" != "$after" ]; then
  echo "solution: phoenix-api pods were still replaced after the fix" >&2
  k -n ledger get pods >&2 || true
  k -n gameday logs "$newest" --tail=20 >&2 || true
  exit 1
fi
kubectl -n ledger wait --for=condition=Ready pod -l app=phoenix-api --timeout=20s

#!/usr/bin/env bash
# Reference solution for k8s/rbac/account-for-the-reporter. Used only by sev
# validate.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
NS=ledger
k() { kubectl --request-timeout=60s -n "$NS" "$@"; }

k create serviceaccount phoenix-reporter
k create role pod-reader --verb=get,list --resource=pods
k create rolebinding phoenix-reporter-reads-pods --role=pod-reader --serviceaccount="$NS:phoenix-reporter"
k set serviceaccount deploy/phoenix-reporter phoenix-reporter
k patch deploy phoenix-web --type=merge -p '{"spec":{"template":{"spec":{"automountServiceAccountToken":false}}}}'
kubectl -n "$NS" rollout status deploy/phoenix-reporter --timeout=90s
kubectl -n "$NS" rollout status deploy/phoenix-web --timeout=60s

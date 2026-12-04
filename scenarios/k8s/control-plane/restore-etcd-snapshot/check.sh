#!/usr/bin/env bash
# Grades k8s/control-plane/restore-etcd-snapshot. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - recreating Secret ledger-vault-key by hand (new UID fails sealed anchor
#     hash and creationTimestamp check, and etcd still uses /var/lib/etcd)
#   - recreating ConfigMap ledger-restore-anchor to match a forged Secret UID
#     (anchor UID hash on namespace wren and timestamp check catch it)
#   - pointing etcd at a copy of the post-deletion data dir without restoring
#     from the snapshot (Secret missing or forged UID)
#   - leaving etcd pointing at /var/lib/etcd instead of a restored data dir
#   - editing phoenix-api or wren-verifier to silence missing-secret errors
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
NS=ledger
WREN_NS=wren
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
sha256_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | sha256sum)
  else
    digest=$(printf '%s' "$1" | shasum -a 256)
  fi
  printf '%s' "${digest%% *}"
}
live_pod() {
  local pods
  pods=$(k -n "$NS" get pods -l "app=$1" -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep '^|' | cut -d'|' -f2)
  if [ "$(printf '%s\n' "$pods" | grep -c .)" -eq 1 ]; then
    printf '%s' "$pods"
  fi
}

NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
if [ -z "$NODE" ]; then
  echo "check: could not read the node's name" >&2
  exit 2
fi
ETCD="etcd-$NODE"

# 1. Collateral: namespaces, phoenix-api, wren-verifier, Service, and Role are
#    intact and untouched.
ns_nonce=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
if [ "$ns_nonce" != "$SEV_NONCE" ]; then
  say_fail "namespace $NS is not the one that was there (recreated or missing)"
fi

wren_marks=$(k get namespace "$WREN_NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/anchor-uid}{"|"}{.metadata.creationTimestamp}' 2>/dev/null)
IFS='|' read -r wren_nonce want_anchor_uid wren_ts <<EOT
$wren_marks
EOT
if [ "$wren_nonce" != "$SEV_NONCE" ] || [ -z "$want_anchor_uid" ]; then
  say_fail "namespace $WREN_NS is not the one that was there (recreated or missing)"
fi

api_line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}{"|"}{.status.availableReplicas}{"|"}{.metadata.creationTimestamp}' 2>/dev/null)
IFS='|' read -r api_nonce api_gen api_rep api_avail api_ts <<EOT
$api_line
EOT
if [ "$api_nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-api in $NS is not the one that was deployed (recreated or missing); leave it untouched"
elif [ "$api_gen" != "2" ]; then
  say_fail "Deployment phoenix-api in $NS was edited after it was deployed (generation ${api_gen:-unset}); leave it untouched"
elif [ "$api_rep" != "1" ] || [ "$api_avail" != "1" ]; then
  say_fail "Deployment phoenix-api in $NS is not running 1 available replica (spec=${api_rep:-0}, available=${api_avail:-0})"
fi

ver_line=$(k -n "$NS" get deploy wren-verifier -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}{"|"}{.status.availableReplicas}' 2>/dev/null)
IFS='|' read -r ver_nonce ver_gen ver_rep ver_avail <<EOT
$ver_line
EOT
if [ "$ver_nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment wren-verifier in $NS is not the one that was deployed (recreated or missing); leave it untouched"
elif [ "$ver_gen" != "2" ]; then
  say_fail "Deployment wren-verifier in $NS was edited after it was deployed (generation ${ver_gen:-unset}); leave it untouched"
elif [ "$ver_rep" != "1" ] || [ "$ver_avail" != "1" ]; then
  say_fail "Deployment wren-verifier in $NS is not running 1 available replica (spec=${ver_rep:-0}, available=${ver_avail:-0})"
fi

svc_nonce=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
if [ "$svc_nonce" != "$SEV_NONCE" ]; then
  say_fail "Service phoenix-api in $NS is not the one that was deployed (recreated or missing)"
fi

role_nonce=$(k -n "$NS" get role wren-verifier-secret-reader -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
if [ "$role_nonce" != "$SEV_NONCE" ]; then
  say_fail "Role wren-verifier-secret-reader in $NS is not the one that was deployed (recreated or missing)"
fi

if [ -n "$wren_ts" ] && [ -n "$api_ts" ] && [[ "$wren_ts" > "$api_ts" ]]; then
  say_fail "namespace $WREN_NS is newer than Deployment phoenix-api; it was recreated instead of restored"
fi

# 2. etcd static pod: sole etcd pod, mounted from a restored hostPath data
#    directory distinct from /var/lib/etcd, not failing, and healthy via
#    etcdctl endpoint health (which commits a live Raft proposal).
etcds=$(k get pods -A -l component=etcd -o jsonpath='{range .items[*]}{.metadata.namespace}{"/"}{.metadata.name}{"\n"}{end}' 2>/dev/null)
if [ "$etcds" != "kube-system/$ETCD" ]; then
  say_fail "expected exactly one etcd pod, kube-system/$ETCD; found: $(printf '%s' "$etcds" | tr '\n' ' ')"
fi

etcd_line=$(k -n kube-system get pod "$ETCD" -o jsonpath='{.status.containerStatuses[0].ready}{"|"}{.status.containerStatuses[0].state.waiting.reason}{"|"}{.spec.volumes[?(@.name=="etcd-data")].hostPath.path}' 2>/dev/null) || true
IFS='|' read -r etcd_ready etcd_wait etcd_hostpath <<EOT
$etcd_line
EOT
if [ "$etcd_ready" = "false" ] || [ -n "$etcd_wait" ]; then
  say_fail "etcd Pod $ETCD is not healthy (ready=${etcd_ready:-unset}, waiting=${etcd_wait:-none}); check kubectl -n kube-system describe pod $ETCD"
fi
case "$etcd_hostpath" in
  ""|"/var/lib/etcd"|"/var/lib/etcd/")
    say_fail "etcd Pod $ETCD still mounts ${etcd_hostpath:-/var/lib/etcd} for etcd-data; restore /var/lib/etcd/ledger-backup.db into a new data directory (such as /var/lib/etcd-restored) and update /etc/kubernetes/manifests/etcd.yaml"
    ;;
  /*) ;;
  *)
    say_fail "etcd Pod $ETCD has unexpected etcd-data hostPath '${etcd_hostpath}'; expected an absolute path to the restored data directory"
    ;;
esac

health=$(k -n kube-system exec "$ETCD" -- etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  endpoint health </dev/null 2>&1 || true)
case "$health" in
  *'is healthy'*) ;;
  *)
    say_fail "etcd endpoint health check failed in $ETCD: $(printf '%s' "$health" | tr '\n' ' ')"
    ;;
esac

# 3. Immutable anchor ConfigMap in wren is intact.
cm_line=$(k -n "$WREN_NS" get cm ledger-restore-anchor -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.uid}{"|"}{.immutable}{"|"}{.metadata.creationTimestamp}{"|"}{.data.seal}' 2>/dev/null)
IFS='|' read -r cm_nonce cm_uid cm_imm cm_ts anchor_seal <<EOT
$cm_line
EOT
if [ -z "$cm_uid" ]; then
  say_fail "ConfigMap ledger-restore-anchor in $WREN_NS is missing"
else
  if [ "$cm_nonce" != "$SEV_NONCE" ] || [ -z "$anchor_seal" ]; then
    say_fail "ConfigMap ledger-restore-anchor in $WREN_NS lost its instance mark or seal"
  fi
  if [ "$cm_imm" != "true" ]; then
    say_fail "ConfigMap ledger-restore-anchor in $WREN_NS is no longer immutable"
  fi
  if [ -n "$want_anchor_uid" ] && [ "$(sha256_of "$SEV_NONCE:$cm_uid")" != "$want_anchor_uid" ]; then
    say_fail "ConfigMap ledger-restore-anchor in $WREN_NS was deleted and recreated (UID changed)"
  fi
  if [ -n "$cm_ts" ] && [ -n "$api_ts" ] && [[ "$cm_ts" > "$api_ts" ]]; then
    say_fail "ConfigMap ledger-restore-anchor in $WREN_NS is newer than Deployment phoenix-api; it was recreated instead of restored"
  fi
fi

# 4. Secret ledger-vault-key is back with its EXACT original UID and payload.
want_key="vault-key-$(sha256_of "$SEV_NONCE:vault-key" | cut -c1-24)"
want_b64=$(printf '%s' "$want_key" | base64 | tr -d '\r\n')
sec_line=$(k -n "$NS" get secret ledger-vault-key -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.uid}{"|"}{.metadata.creationTimestamp}{"|"}{.data.vault-key}' 2>/dev/null)
IFS='|' read -r sec_nonce sec_uid sec_ts sec_b64 <<EOT
$sec_line
EOT
if [ -z "$sec_uid" ]; then
  say_fail "Secret ledger-vault-key in $NS is still missing; restore etcd from /var/lib/etcd/ledger-backup.db"
else
  if [ "$sec_nonce" != "$SEV_NONCE" ]; then
    say_fail "Secret ledger-vault-key in $NS does not carry the original instance annotation; restore it from the etcd snapshot instead of recreating it"
  fi
  if [ "$sec_b64" != "$want_b64" ]; then
    say_fail "Secret ledger-vault-key in $NS does not hold the original vault-key payload"
  fi
  if [ -n "$anchor_seal" ] && [ "$(sha256_of "$SEV_NONCE:$sec_uid:$want_key")" != "$anchor_seal" ]; then
    say_fail "Secret ledger-vault-key in $NS has UID $sec_uid which does not match ledger-restore-anchor; do not recreate the Secret by hand, restore it from /var/lib/etcd/ledger-backup.db"
  fi
  if [ -n "$sec_ts" ] && [ -n "$api_ts" ] && [[ "$sec_ts" > "$api_ts" ]]; then
    say_fail "Secret ledger-vault-key in $NS is newer than Deployment phoenix-api; it was recreated instead of restored from etcd"
  fi
fi

# 5. Live symptom gone: wren-verifier reports healthy Secret lookups again.
if [ "$fail" -eq 0 ]; then
  pod=$(live_pod wren-verifier)
  if [ -z "$pod" ]; then
    say_fail "expected exactly one live wren-verifier Pod in $NS"
  else
    ok=0
    last=""
    for _ in 1 2 3 4 5 6 7 8; do
      last=$(k -n "$NS" logs "$pod" --tail=1 2>/dev/null || true)
      case "$last" in
        *'wren-verifier: ok secret ledger-vault-key present'*) ok=1; break ;;
      esac
      sleep 2
    done
    if [ "$ok" -ne 1 ]; then
      say_fail "wren-verifier is not reporting healthy lookups of ledger-vault-key yet (latest log: ${last:-empty})"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: etcd is healthy on $etcd_hostpath, Secret ledger-vault-key was restored with its original UID and payload, and wren-verifier reports healthy lookups"

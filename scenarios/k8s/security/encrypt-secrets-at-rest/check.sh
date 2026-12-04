#!/usr/bin/env bash
# Grades k8s/security/encrypt-secrets-at-rest. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - enabling encryption on kube-apiserver without re-encrypting ledger-db-creds
#   - listing identity before aescbc/secretbox (Secret remains plaintext in etcd)
#   - using an unaccepted provider (e.g. aesgcm) instead of aescbc or secretbox
#   - deleting and recreating ledger-db-creds (UID changes) or altering its password
#   - writing fake encrypted bytes directly into etcd (Secret becomes unreadable)
#   - modifying phoenix-api or restarting/replacing etcd
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
NS=ledger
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

NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
if [ -z "$NODE" ]; then
  echo "check: could not read the node's name" >&2
  exit 2
fi
ETCD="etcd-$NODE"
APISERVER="kube-apiserver-$NODE"

# 1. Collateral: namespace ledger, etcd, and phoenix-api are untouched.
marks=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/etcd}{"|"}{.metadata.annotations.ledger\.internal/secret-uid}' 2>/dev/null)
IFS='|' read -r ns_nonce want_etcd want_uid_hash <<EOT
$marks
EOT
if [ "$ns_nonce" != "$SEV_NONCE" ] || [ -z "$want_etcd" ] || [ -z "$want_uid_hash" ]; then
  say_fail "namespace $NS is not the one that was there (recreated or missing)"
fi

etcd_state=$(k -n kube-system get pod "$ETCD" -o jsonpath='{.metadata.uid}{"/"}{.status.containerStatuses[0].restartCount}{"|"}{.status.containerStatuses[0].ready}' 2>/dev/null)
if [ -n "$want_etcd" ] && [ "${etcd_state%%|*}" != "$want_etcd" ]; then
  say_fail "etcd Pod $ETCD was restarted or replaced; leave etcd untouched"
elif [ "${etcd_state##*|}" != "true" ]; then
  say_fail "etcd Pod $ETCD is not ready"
fi

dep_line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}{"|"}{.status.availableReplicas}' 2>/dev/null)
IFS='|' read -r dep_nonce dep_gen dep_rep dep_avail <<EOT
$dep_line
EOT
if [ "$dep_nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-api in $NS is not the one that was deployed (recreated or missing); leave it untouched"
elif [ "$dep_gen" != "2" ]; then
  say_fail "Deployment phoenix-api in $NS was edited after it was deployed (generation ${dep_gen:-unset}); leave it untouched"
elif [ "$dep_rep" != "1" ] || [ "$dep_avail" != "1" ]; then
  say_fail "Deployment phoenix-api in $NS is not running 1 available replica (spec=${dep_rep:-0}, available=${dep_avail:-0})"
fi

svc_nonce=$(k -n "$NS" get svc phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
if [ "$svc_nonce" != "$SEV_NONCE" ]; then
  say_fail "Service phoenix-api in $NS is not the one that was deployed (recreated or missing)"
fi

# 2. kube-apiserver mirror pod is ready and wired to the encryption config.
apiservers=$(k get pods -A -l component=kube-apiserver -o jsonpath='{range .items[*]}{.metadata.namespace}{"/"}{.metadata.name}{"\n"}{end}' 2>/dev/null)
if [ "$apiservers" != "kube-system/$APISERVER" ]; then
  say_fail "expected exactly one kube-apiserver pod, kube-system/$APISERVER; found: $(printf '%s' "$apiservers" | tr '\n' ' ')"
fi

api_status=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
  api_status=$(k -n kube-system get pod "$APISERVER" -o jsonpath='{.status.containerStatuses[0].ready}{"|"}{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null) || true
  case "$api_status" in
    'true|'*) break ;;
    *'|CrashLoopBackOff') break ;;
  esac
  sleep 3
done
case "$api_status" in
  'true|'*) ;;
  *'|CrashLoopBackOff') say_fail "kube-apiserver ($APISERVER) is in CrashLoopBackOff; check /etc/kubernetes/manifests/kube-apiserver.yaml and /etc/kubernetes/enc/encryption-config.yaml" ;;
  *) say_fail "kube-apiserver ($APISERVER) is not ready yet" ;;
esac

flags=$(k -n kube-system get pod "$APISERVER" -o jsonpath='{.spec.containers[0].command}' 2>/dev/null)
case "$flags" in
  *'"--encryption-provider-config=/etc/kubernetes/enc/encryption-config.yaml"'*) ;;
  *--encryption-provider-config=*)
    say_fail "kube-apiserver sets --encryption-provider-config to another path; configure --encryption-provider-config=/etc/kubernetes/enc/encryption-config.yaml"
    ;;
  *)
    say_fail "kube-apiserver does not set --encryption-provider-config=/etc/kubernetes/enc/encryption-config.yaml"
    ;;
esac

mounts=$(k -n kube-system get pod "$APISERVER" -o jsonpath='{.spec.containers[0].volumeMounts[*].mountPath}' 2>/dev/null)
case " $mounts " in
  *' /etc/kubernetes/enc '*|*' /etc/kubernetes/enc/encryption-config.yaml '*) ;;
  *)
    say_fail "kube-apiserver does not mount /etc/kubernetes/enc into the container"
    ;;
esac

# 3. Secret ledger-db-creds is readable through the API with its original UID,
#    nonce annotation, and password value intact.
want_pass="ledger-db-$(sha256_of "$SEV_NONCE:db-password" | cut -c1-16)"
want_b64=$(printf '%s' "$want_pass" | base64 | tr -d '\r\n')
sec_line=$(k -n "$NS" get secret ledger-db-creds -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.uid}{"|"}{.data.password}' 2>/dev/null)
IFS='|' read -r sec_nonce sec_uid sec_b64 <<EOT
$sec_line
EOT
if [ -z "$sec_uid" ]; then
  say_fail "Secret ledger-db-creds in $NS is missing or unreadable through the API server (check that identity: {} is present as fallback in encryption-config.yaml)"
else
  if [ "$sec_nonce" != "$SEV_NONCE" ]; then
    say_fail "Secret ledger-db-creds in $NS lost its instance annotation; re-encrypt it in place instead of recreating it"
  fi
  if [ -n "$want_uid_hash" ] && [ "$(sha256_of "$SEV_NONCE:$sec_uid")" != "$want_uid_hash" ]; then
    say_fail "Secret ledger-db-creds in $NS was deleted and recreated (UID changed); re-encrypt the existing Secret in place with kubectl replace"
  fi
  if [ "$sec_b64" != "$want_b64" ]; then
    say_fail "Secret ledger-db-creds in $NS no longer decodes to the original password value"
  fi
fi

# 4. Raw etcd value is encrypted with aescbc or secretbox and holds no
#    clear-text password bytes.
raw_etcd=$(k -n kube-system exec "$ETCD" -- etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  get /registry/secrets/ledger/ledger-db-creds --print-value-only 2>/dev/null | LC_ALL=C tr -cd '[:print:]') || true

if [ -z "$raw_etcd" ]; then
  say_fail "could not read /registry/secrets/ledger/ledger-db-creds from etcd ($ETCD)"
else
  case "$raw_etcd" in
    k8s:enc:aescbc:v1:?*:*|k8s:enc:secretbox:v1:?*:*)
      if [ "${#raw_etcd}" -lt 32 ]; then
        say_fail "etcd value for ledger-db-creds is unexpectedly short; re-encrypt the Secret through kube-apiserver"
      fi
      ;;
    k8s:enc:*)
      prefix=$(printf '%.32s' "$raw_etcd")
      say_fail "Secret ledger-db-creds in etcd uses an unaccepted encryption provider ($prefix...); configure aescbc or secretbox as the first provider"
      ;;
    *)
      say_fail "Secret ledger-db-creds is still stored unencrypted in etcd; list aescbc or secretbox before identity and re-encrypt the Secret in place"
      ;;
  esac
  case "$raw_etcd" in
    *"$want_pass"*)
      say_fail "clear-text password bytes for ledger-db-creds are still present in etcd; re-encrypt the Secret after enabling encryption"
      ;;
  esac
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: kube-apiserver encrypts Secrets at rest, ledger-db-creds is encrypted in etcd with its original data intact, and phoenix-api and etcd are untouched"

#!/usr/bin/env bash
# Grades k8s/security/apiserver-audit-log. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster (reads /audit/audit.log via the
# standing read-only wren-log-reader pod); stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - missing or wrong audit flags (policy file, log path, maxage/maxbackup/maxsize)
#   - logging secrets at Metadata or Request instead of RequestResponse
#   - logging pods at RequestResponse or Request instead of Metadata
#   - logging configmaps in ledger instead of suppressing them at level None
#   - catch-all rule placed before the specific ledger rules
#   - static/forged audit.log without real post-restart responseObject/UID/nonce
#   - modifying wren-probe, wren-log-reader, ledger-audit-target, or ledger-info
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
untouched() {
  local name=$1 ns=$2 want=$3 line nonce gen rep avail
  line=$(k -n "$ns" get deploy "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}{"|"}{.status.availableReplicas}' 2>/dev/null)
  IFS='|' read -r nonce gen rep avail <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "Deployment $name in $ns is not the one that was deployed (recreated or missing); leave it untouched"
  elif [ "$gen" != "2" ]; then
    say_fail "Deployment $name in $ns was edited after it was deployed (generation ${gen:-unset}); leave it untouched"
  elif [ "$rep" != "$want" ] || [ "$avail" != "$want" ]; then
    say_fail "Deployment $name in $ns is not running $want available replica(s) (spec=${rep:-0}, available=${avail:-0})"
  fi
}

NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
if [ -z "$NODE" ]; then
  echo "check: could not read the node's name" >&2
  exit 2
fi
APISERVER="kube-apiserver-$NODE"

# 1. Collateral intact: namespaces, target objects, wren-probe, wren-log-reader.
ns_marks=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/secret-uid}' 2>/dev/null)
IFS='|' read -r ns_nonce want_uid_hash <<EOT
$ns_marks
EOT
if [ "$ns_nonce" != "$SEV_NONCE" ] || [ -z "$want_uid_hash" ]; then
  say_fail "namespace $NS is not the one that was there (recreated or missing)"
fi

wren_line=$(k get namespace "$WREN_NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.labels.ledger\.internal/platform}{"|"}{.metadata.creationTimestamp}' 2>/dev/null)
IFS='|' read -r wren_nonce wren_label wren_ts <<EOT
$wren_line
EOT
probe_ts=$(k -n "$NS" get deploy wren-probe -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)
if [ "$wren_nonce" != "$SEV_NONCE" ] || [ "$wren_label" != "wren" ]; then
  say_fail "namespace $WREN_NS is missing or recreated; leave it untouched"
elif [ -n "$wren_ts" ] && [ -n "$probe_ts" ] && [[ "$wren_ts" > "$probe_ts" ]]; then
  say_fail "namespace $WREN_NS was recreated after wren-probe was deployed"
fi

untouched wren-probe "$NS" 1
untouched wren-log-reader "$WREN_NS" 1

sec_line=$(k -n "$NS" get secret ledger-audit-target -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.uid}' 2>/dev/null)
IFS='|' read -r sec_nonce sec_uid <<EOT
$sec_line
EOT
if [ "$sec_nonce" != "$SEV_NONCE" ] || [ -z "$sec_uid" ]; then
  say_fail "Secret ledger-audit-target in $NS is missing or recreated; leave it untouched"
elif [ -n "$want_uid_hash" ] && [ "$(sha256_of "$SEV_NONCE:$sec_uid")" != "$want_uid_hash" ]; then
  say_fail "Secret ledger-audit-target in $NS was recreated (UID changed); leave it untouched"
fi

cm_nonce=$(k -n "$NS" get configmap ledger-info -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
if [ "$cm_nonce" != "$SEV_NONCE" ]; then
  say_fail "ConfigMap ledger-info in $NS is missing or recreated; leave it untouched"
fi

# 2. kube-apiserver mirror pod is ready and has all required audit flags/mounts.
apiservers=$(k get pods -A -l component=kube-apiserver -o jsonpath='{range .items[*]}{.metadata.namespace}{"/"}{.metadata.name}{"\n"}{end}' 2>/dev/null)
if [ "$apiservers" != "kube-system/$APISERVER" ]; then
  say_fail "expected exactly one kube-apiserver pod, kube-system/$APISERVER; found: $(printf '%s' "$apiservers" | tr '\n' ' ')"
fi

api_status=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
  api_status=$(k -n kube-system get pod "$APISERVER" -o jsonpath='{.status.containerStatuses[0].ready}{"|"}{.status.containerStatuses[0].state.waiting.reason}{"|"}{.status.containerStatuses[0].state.running.startedAt}' 2>/dev/null) || true
  case "$api_status" in
    'true|'*) break ;;
    *'|CrashLoopBackOff|'*) break ;;
  esac
  sleep 3
done
IFS='|' read -r api_ready api_wait api_started <<EOT
$api_status
EOT
if [ "$api_ready" != "true" ]; then
  if [ "$api_wait" = "CrashLoopBackOff" ]; then
    say_fail "kube-apiserver ($APISERVER) is in CrashLoopBackOff; verify /etc/kubernetes/audit/policy.yaml and /etc/kubernetes/manifests/kube-apiserver.yaml"
  else
    say_fail "kube-apiserver ($APISERVER) is not ready yet"
  fi
fi
started_sec=$(printf '%.19s' "$api_started")

flags=$(k -n kube-system get pod "$APISERVER" -o jsonpath='{.spec.containers[0].command}' 2>/dev/null)
check_flag() {
  local want=$1 desc=$2
  case "$flags" in
    *"\"$want\""*) ;;
    *) say_fail "kube-apiserver is missing required flag $want ($desc)" ;;
  esac
}
check_flag "--audit-policy-file=/etc/kubernetes/audit/policy.yaml" "audit policy path"
check_flag "--audit-log-path=/var/log/kubernetes/audit/audit.log" "audit log output path"
check_flag "--audit-log-maxage=30" "30-day retention"
check_flag "--audit-log-maxbackup=10" "10 backup files"
check_flag "--audit-log-maxsize=100" "100 MB rotation size"

mounts=$(k -n kube-system get pod "$APISERVER" -o jsonpath='{.spec.containers[0].volumeMounts[*].mountPath}' 2>/dev/null)
case " $mounts " in
  *' /etc/kubernetes/audit '*|*' /etc/kubernetes/audit/policy.yaml '*) ;;
  *) say_fail "kube-apiserver does not mount /etc/kubernetes/audit into the container" ;;
esac
case " $mounts " in
  *' /var/log/kubernetes/audit '*) ;;
  *) say_fail "kube-apiserver does not mount /var/log/kubernetes/audit into the container" ;;
esac

# 3. Verify live audit events written to /var/log/kubernetes/audit/audit.log
#    after kube-apiserver started, via the standing read-only wren-log-reader.
reader_lines=$(k -n "$WREN_NS" get pods -l app=wren-log-reader -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"|"}{.status.phase}{"|"}{.metadata.ownerReferences[?(@.controller==true)].kind}{"/"}{.metadata.ownerReferences[?(@.controller==true)].name}{"\n"}{end}' 2>/dev/null | grep '^|' || true)
reader_count=$(printf '%s\n' "$reader_lines" | grep -c .) || true
reader_pod=""
if [ "$reader_count" -ne 1 ]; then
  say_fail "expected exactly 1 running wren-log-reader pod in $WREN_NS (found $reader_count); do not add or remove pods there"
else
  IFS='|' read -r _ reader_name reader_phase reader_owner <<EOT
$reader_lines
EOT
  case "$reader_phase|$reader_owner" in
    Running'|ReplicaSet/wren-log-reader-'*) reader_pod=$reader_name ;;
    *) say_fail "wren-log-reader pod $reader_name is not a Running ReplicaSet-owned pod (phase=${reader_phase:-unset}, owner=${reader_owner:-none})" ;;
  esac
fi

if [ -n "$reader_pod" ]; then
  # Retry briefly so wren-probe completes at least one post-restart poll cycle.
  sec_rr_ok=0
  sec_bad=0
  pod_meta_ok=0
  pod_bad=0
  cm_events=0
  log_found=0
  for _ in 1 2 3 4 5 6 7 8; do
    audit_lines=$(k -n "$WREN_NS" exec "$reader_pod" -- tail -n 1000 /audit/audit.log 2>/dev/null) || true
    if [ -n "$audit_lines" ]; then
      log_found=1
      counts=$(printf '%s\n' "$audit_lines" | awk -v since="$started_sec" -v uid="$sec_uid" -v nonce="$SEV_NONCE" '
        {
          ts = ""
          p = index($0, "\"requestReceivedTimestamp\":\"")
          if (p > 0) {
            ts = substr($0, p + 28, 19)
          } else {
            p = index($0, "\"stageTimestamp\":\"")
            if (p > 0) ts = substr($0, p + 18, 19)
          }
          if (since != "" && ts != "" && ts < since) next

          oref_start = index($0, "\"objectRef\":{")
          if (oref_start == 0) next
          rest = substr($0, oref_start + 13)
          oref_end = index(rest, "}")
          if (oref_end == 0) next
          oref = substr(rest, 1, oref_end - 1)

          if (index(oref, "\"namespace\":\"ledger\"") == 0) next

          if (index(oref, "\"resource\":\"configmaps\"") > 0) {
            cm_events++
            next
          }

          is_probe = (index($0, "\"username\":\"system:serviceaccount:ledger:wren-probe\"") > 0)

          if (index(oref, "\"resource\":\"secrets\"") > 0 && index(oref, "\"name\":\"ledger-audit-target\"") > 0 && is_probe) {
            if (index($0, "\"level\":\"RequestResponse\"") > 0) {
              if (index($0, "\"responseObject\":{") > 0 && index($0, uid) > 0 && index($0, nonce) > 0) {
                sec_rr_ok++
              }
            } else {
              sec_bad++
            }
            next
          }

          if (index(oref, "\"resource\":\"pods\"") > 0 && is_probe) {
            if (index($0, "\"level\":\"Metadata\"") > 0 && index($0, "\"responseObject\"") == 0) {
              pod_meta_ok++
            } else {
              pod_bad++
            }
            next
          }
        }
        END {
          printf "%d|%d|%d|%d|%d\n", sec_rr_ok+0, sec_bad+0, pod_meta_ok+0, pod_bad+0, cm_events+0
        }
      ')
      IFS='|' read -r sec_rr_ok sec_bad pod_meta_ok pod_bad cm_events <<EOT
$counts
EOT
      if [ $(( sec_rr_ok + sec_bad )) -ge 1 ] && [ $(( pod_meta_ok + pod_bad )) -ge 1 ]; then
        break
      fi
    fi
    sleep 3
  done

  if [ "$log_found" -eq 0 ]; then
    say_fail "audit log /var/log/kubernetes/audit/audit.log does not exist or is empty"
  else
    if [ "$sec_bad" -ge 1 ]; then
      say_fail "audit events for Secret ledger-audit-target in ledger were logged at the wrong level; expected RequestResponse with responseObject"
    elif [ "$sec_rr_ok" -lt 1 ]; then
      say_fail "no RequestResponse audit event with responseObject found for wren-probe reading Secret ledger-audit-target in ledger since kube-apiserver started"
    fi

    if [ "$pod_bad" -ge 1 ]; then
      say_fail "audit events for pods in ledger were logged above Metadata (or carried responseObject); pods in ledger must be audited at Metadata only"
    elif [ "$pod_meta_ok" -lt 1 ]; then
      say_fail "no Metadata audit event found for wren-probe listing pods in ledger since kube-apiserver started"
    fi

    if [ "$cm_events" -ge 1 ]; then
      say_fail "found $cm_events audit event(s) for configmaps in ledger; configmaps in ledger must be suppressed with level: None"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: kube-apiserver writes live JSON audit logs to /var/log/kubernetes/audit/audit.log with RequestResponse for ledger secrets, Metadata for ledger pods, and None for ledger configmaps"

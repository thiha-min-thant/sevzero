#!/usr/bin/env bash
# Grades k8s/security/build-hardened-pod. Exit 0 pass, 1 fail. One FAIL line
# per problem; stays well inside 2 minutes; written for bash 3.2.
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
NS=ledger
DEPLOY=ledger-vault
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# rolled_out DEPLOY NAMESPACE: every replica runs the current pod template
# and is ready and available. Waits up to 45 s; changes nothing.
rolled_out() {
  kubectl -n "$2" rollout status "deploy/$1" --timeout=45s >/dev/null 2>&1 || return 1
  local line want updated ready available total
  line=$(k -n "$2" get deploy "$1" -o jsonpath='{.spec.replicas}{"|"}{.status.updatedReplicas}{"|"}{.status.readyReplicas}{"|"}{.status.availableReplicas}{"|"}{.status.replicas}' 2>/dev/null)
  IFS='|' read -r want updated ready available total <<EOT
$line
EOT
  [ "$want" = "1" ] && [ "$updated" = "1" ] && [ "$ready" = "1" ] && [ "$available" = "1" ] && [ "$total" = "1" ]
}

# live_pod_for_deploy DEPLOY NAMESPACE: the single non-terminating pod owned
# by DEPLOY's active ReplicaSet, independent of pod labels.
live_pod_for_deploy() {
  local deploy=$1 ns=$2 rs pods
  rs=$(k -n "$ns" get rs -o jsonpath='{range .items[*]}{.metadata.ownerReferences[0].name}{"|"}{.spec.replicas}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | awk -F'|' -v d="$deploy" '$1 == d && $2 == "1" { print $3; exit }')
  if [ -z "$rs" ]; then
    return 0
  fi
  pods=$(k -n "$ns" get pods -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.ownerReferences[0].name}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | awk -F'|' -v r="$rs" '$1 == "" && $2 == r { print $3 }')
  if [ "$(printf '%s\n' "$pods" | grep -c .)" -eq 1 ]; then
    printf '%s' "$pods"
  fi
}

# 1. Collateral objects untouched.
ns_nonce=$(k get namespace "$NS" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
if [ "$ns_nonce" != "$SEV_NONCE" ]; then
  say_fail "Namespace $NS is missing or was recreated; leave it untouched"
fi

cm_line=$(k -n "$NS" get configmap vault-config -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.data.mode}{"|"}{.data.region}' 2>/dev/null)
IFS='|' read -r cm_nonce cm_mode cm_region <<EOT
$cm_line
EOT
if [ "$cm_nonce" != "$SEV_NONCE" ] || [ "$cm_mode" != "strict" ] || [ "$cm_region" != "eu-central-1" ]; then
  say_fail "ConfigMap vault-config in $NS was modified, recreated, or deleted; leave it untouched"
fi

# 2. Deployment spec and securityContext fields.
if ! k -n "$NS" get deploy "$DEPLOY" >/dev/null 2>&1; then
  say_fail "Deployment $DEPLOY does not exist in namespace $NS"
else
  spec_line=$(k -n "$NS" get deploy "$DEPLOY" -o jsonpath='{.spec.replicas}{"|"}{.spec.template.spec.securityContext.runAsNonRoot}{"|"}{.spec.template.spec.securityContext.runAsUser}{"|"}{.spec.template.spec.securityContext.seccompProfile.type}{"|"}{.spec.template.spec.containers[0].securityContext.runAsNonRoot}{"|"}{.spec.template.spec.containers[0].securityContext.runAsUser}{"|"}{.spec.template.spec.containers[0].securityContext.seccompProfile.type}{"|"}{.spec.template.spec.containers[0].securityContext.readOnlyRootFilesystem}{"|"}{.spec.template.spec.containers[0].securityContext.allowPrivilegeEscalation}{"|"}{.spec.template.spec.containers[0].securityContext.capabilities.drop[*]}{"|"}{.spec.template.spec.containers[0].securityContext.capabilities.add[*]}{"|"}{.spec.template.spec.volumes[*].hostPath.path}' 2>/dev/null)
  IFS='|' read -r replicas p_nonroot p_uid p_seccomp c_nonroot c_uid c_seccomp c_ro c_ape c_drop c_add hostpaths <<EOT
$spec_line
EOT

  if [ "$replicas" != "1" ]; then
    say_fail "Deployment $DEPLOY has replicas=${replicas:-0}, expected 1"
  fi
  if [ "$c_nonroot" = "false" ] || { [ "$c_nonroot" != "true" ] && [ "$p_nonroot" != "true" ]; }; then
    say_fail "runAsNonRoot: true must be enforced on pod or container securityContext"
  fi
  eff_uid=${c_uid:-$p_uid}
  if [ "$eff_uid" != "10001" ]; then
    say_fail "runAsUser must be 10001 (got '${eff_uid:-unset}')"
  fi
  eff_seccomp=${c_seccomp:-$p_seccomp}
  if [ "$eff_seccomp" != "RuntimeDefault" ]; then
    say_fail "seccompProfile.type must be RuntimeDefault (got '${eff_seccomp:-unset}')"
  fi
  if [ "$c_ro" != "true" ]; then
    say_fail "readOnlyRootFilesystem: true must be set on the container securityContext"
  fi
  if [ "$c_ape" != "false" ]; then
    say_fail "allowPrivilegeEscalation: false must be set on the container securityContext"
  fi
  case " $c_drop " in
    *" ALL "*|*" all "*) ;;
    *) say_fail "capabilities.drop must include ALL (got '${c_drop:-none}')" ;;
  esac
  if [ -n "$c_add" ]; then
    say_fail "capabilities.add must be empty (got '$c_add')"
  fi
  if [ -n "$hostpaths" ]; then
    say_fail "the pod mounts a hostPath volume ($hostpaths); use an emptyDir volume instead"
  fi

  # Check that /tmp is backed by a writable emptyDir volume.
  tmp_vol=$(k -n "$NS" get deploy "$DEPLOY" -o jsonpath='{range .spec.template.spec.containers[0].volumeMounts[*]}{.mountPath}{"|"}{.name}{"|"}{.readOnly}{"\n"}{end}' 2>/dev/null \
    | awk -F'|' '$1 == "/tmp" && $3 != "true" { print $2; exit }')
  if [ -z "$tmp_vol" ]; then
    say_fail "no writable volumeMount at /tmp on the container"
  else
    has_emptydir=$(k -n "$NS" get deploy "$DEPLOY" -o jsonpath='{range .spec.template.spec.volumes[*]}{.name}{"|"}{.emptyDir}{"\n"}{end}' 2>/dev/null \
      | awk -F'|' -v v="$tmp_vol" '$1 == v && $2 != "" { print "yes"; exit }')
    if [ "$has_emptydir" != "yes" ]; then
      say_fail "volume '$tmp_vol' mounted at /tmp is not an emptyDir volume"
    fi
  fi

  # 3. Rollout and live runtime checks inside the running pod.
  if ! rolled_out "$DEPLOY" "$NS"; then
    say_fail "Deployment $DEPLOY is not 1/1 Ready (kubectl -n $NS get pods)"
  else
    pod=$(live_pod_for_deploy "$DEPLOY" "$NS")
    if [ -z "$pod" ]; then
      say_fail "could not find a single running pod for Deployment $DEPLOY"
    else
      probe='grep -E "^(Uid|CapEff|CapBnd|NoNewPrivs|Seccomp):" /proc/1/status; if touch /ro-test 2>/dev/null; then rm -f /ro-test; echo "RO_TEST=writable"; else echo "RO_TEST=readonly"; fi; if [ -f /tmp/ready ] && touch /tmp/ready 2>/dev/null; then echo "READY=ok"; elif [ -f /tmp/ready ]; then echo "READY=not-writable"; else echo "READY=missing"; fi'
      facts=""
      ready_state=""
      for _ in 1 2 3 4; do
        facts=$(k -n "$NS" exec "$pod" -- sh -c "$probe" 2>/dev/null)
        ready_state=$(printf '%s\n' "$facts" | awk -F= '$1 == "READY" { print $2 }')
        if [ "$ready_state" = "ok" ]; then
          break
        fi
        sleep 2
      done

      if [ -z "$facts" ]; then
        say_fail "could not inspect running container in pod $pod"
      else
        field() { printf '%s\n' "$facts" | awk -v key="$1:" '$1 == key { print $2 }'; }
        uid=$(field Uid)
        capeff=$(field CapEff)
        capbnd=$(field CapBnd)
        nnp=$(field NoNewPrivs)
        seccomp=$(field Seccomp)
        ro_test=$(printf '%s\n' "$facts" | awk -F= '$1 == "RO_TEST" { print $2 }')

        if [ "$uid" != "10001" ]; then
          say_fail "live /proc/1/status reports Uid ${uid:-unknown}, expected 10001"
        fi
        if [ "$capeff" != "0000000000000000" ]; then
          say_fail "live /proc/1/status reports CapEff ${capeff:-unknown}, expected 0000000000000000"
        fi
        if [ "$capbnd" != "0000000000000000" ]; then
          say_fail "live /proc/1/status reports CapBnd ${capbnd:-unknown}, expected 0000000000000000"
        fi
        if [ "$nnp" != "1" ]; then
          say_fail "live /proc/1/status reports NoNewPrivs ${nnp:-unknown}, expected 1"
        fi
        if [ "$seccomp" != "2" ]; then
          say_fail "live /proc/1/status reports Seccomp ${seccomp:-unknown}, expected 2"
        fi
        if [ "$ro_test" != "readonly" ]; then
          say_fail "root filesystem is writable (touch /ro-test succeeded)"
        fi
        if [ "$ready_state" != "ok" ]; then
          say_fail "/tmp/ready is ${ready_state:-missing}; the container must write a writable heartbeat file at /tmp/ready"
        fi
      fi
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: ledger-vault runs 1/1 Ready as UID 10001 with all capabilities dropped, RuntimeDefault seccomp, read-only rootfs, writable /tmp emptyDir heartbeat, and vault-config intact"

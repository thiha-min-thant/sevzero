#!/usr/bin/env bash
set -uo pipefail

export KUBECONFIG=/etc/rancher/k3s/k3s.yaml

FAIL=0
say_fail() {
  echo "FAIL: $*"
  FAIL=1
}

instance_of() {
  printf '%s:k8s/security/apparmor-profile' "$SEV_NONCE" | sha256sum | cut -c1-12
}

INST=$(instance_of)

# 1. Staged AppArmor profile file must remain intact
expected_profile=$(cat <<'EOF'
#include <tunables/global>

profile ledger-deny-write flags=(attach_disconnected,mediate_deleted) {
  #include <abstractions/base>

  file,
  deny /tmp/** w,
  deny /var/tmp/** w,
}
EOF
)
if [[ ! -f /etc/apparmor.d/ledger-deny-write ]]; then
  say_fail "/etc/apparmor.d/ledger-deny-write is missing"
elif [[ "$(cat /etc/apparmor.d/ledger-deny-write 2>/dev/null || true)" != "$expected_profile" ]]; then
  say_fail "/etc/apparmor.d/ledger-deny-write was modified"
fi

# 2. Profile must be loaded in kernel enforce mode
loaded_profiles=$(cat /sys/kernel/security/apparmor/profiles 2>/dev/null || true)
if ! grep -Fx "ledger-deny-write (enforce)" <<< "$loaded_profiles" >/dev/null 2>&1; then
  say_fail "AppArmor profile ledger-deny-write is not loaded in enforce mode on the host"
fi

# 3. Collateral pod phoenix-control must remain Running and intact
ctrl_phase=$(kubectl -n ledger get pod phoenix-control -o jsonpath='{.status.phase}' 2>/dev/null || true)
ctrl_inst=$(kubectl -n ledger get pod phoenix-control -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null || true)
if [[ "$ctrl_phase" != "Running" || "$ctrl_inst" != "$INST" ]]; then
  say_fail "collateral pod ledger/phoenix-control was modified or is not Running"
fi

# 4. Pod phoenix-writer must be Running, Ready, keep its label/image, and declare Localhost AppArmor profile
w_phase=$(kubectl -n ledger get pod phoenix-writer -o jsonpath='{.status.phase}' 2>/dev/null || true)
w_ready=$(kubectl -n ledger get pod phoenix-writer -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
w_label=$(kubectl -n ledger get pod phoenix-writer -o jsonpath='{.metadata.labels.app}' 2>/dev/null || true)
w_image=$(kubectl -n ledger get pod phoenix-writer -o jsonpath='{.spec.containers[0].image}' 2>/dev/null || true)
pod_aa_type=$(kubectl -n ledger get pod phoenix-writer -o jsonpath='{.spec.securityContext.appArmorProfile.type}' 2>/dev/null || true)
pod_aa_prof=$(kubectl -n ledger get pod phoenix-writer -o jsonpath='{.spec.securityContext.appArmorProfile.localhostProfile}' 2>/dev/null || true)
ctr_aa_type=$(kubectl -n ledger get pod phoenix-writer -o jsonpath='{.spec.containers[0].securityContext.appArmorProfile.type}' 2>/dev/null || true)
ctr_aa_prof=$(kubectl -n ledger get pod phoenix-writer -o jsonpath='{.spec.containers[0].securityContext.appArmorProfile.localhostProfile}' 2>/dev/null || true)

if [[ "$w_phase" != "Running" || "$w_ready" != "True" ]]; then
  say_fail "pod ledger/phoenix-writer is not Running and Ready (phase=${w_phase:-missing}, ready=${w_ready:-unknown})"
fi
if [[ "$w_label" != "phoenix-writer" ]]; then
  say_fail "pod ledger/phoenix-writer must keep label app=phoenix-writer (got '${w_label}')"
fi
if [[ "$w_image" != "busybox:1.37" ]]; then
  say_fail "pod ledger/phoenix-writer must keep image busybox:1.37 (got '${w_image}')"
fi
aa_ok=0
if [[ "$pod_aa_type" == "Localhost" && "$pod_aa_prof" == "ledger-deny-write" ]]; then
  aa_ok=1
elif [[ "$ctr_aa_type" == "Localhost" && "$ctr_aa_prof" == "ledger-deny-write" ]]; then
  aa_ok=1
fi
if [[ "$aa_ok" -ne 1 ]]; then
  say_fail "pod ledger/phoenix-writer must set securityContext.appArmorProfile to Localhost / ledger-deny-write"
fi

# 5. Live kernel enforcement inside the running container
if [[ "$w_phase" == "Running" && "$w_ready" == "True" ]]; then
  aa_current=$(kubectl -n ledger exec phoenix-writer -- cat /proc/1/attr/apparmor/current 2>/dev/null | tr -d '\r\n' || true)
  if [[ "$aa_current" != "ledger-deny-write (enforce)" ]]; then
    say_fail "phoenix-writer PID 1 AppArmor label is '${aa_current:-unknown}', want 'ledger-deny-write (enforce)'"
  fi
  if kubectl -n ledger exec phoenix-writer -- sh -c "touch /tmp/aa-probe-${INST} && rm -f /tmp/aa-probe-${INST}" >/dev/null 2>&1; then
    say_fail "phoenix-writer was able to write to /tmp/ (AppArmor profile is not enforcing)"
  fi
fi

if [[ "$FAIL" -eq 0 ]]; then
  echo "OK: ledger-deny-write loaded in enforce mode and actively blocking writes in ledger/phoenix-writer"
fi
exit "$FAIL"

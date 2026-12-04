#!/usr/bin/env bash
# Grades k8s/security/reduce-host-footprint. Exit 0 pass, 1 fail. One FAIL line
# per problem; never changes the cluster; stays well inside 2 minutes. Grades
# live kernel state (/proc/1/status, /proc/self/ns/* vs node, /proc/mounts,
# token absence, live phoenix-web caller) alongside Deployment identity.
#
# Rejects (reviewers can try them):
#   - leaving hostNetwork, hostPID, or hostIPC enabled
#   - leaving privileged: true, runAsUser: 0, capabilities, or writable rootfs
#   - keeping the /host/etc hostPath mount, or replacing emptyDir with hostPath
#   - leaving the ServiceAccount token mounted
#   - changing image/command or deleting and recreating Deployment phoenix-agent
#   - breaking port 8080 responses to phoenix-web, or editing phoenix-web / Service
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
cd "$SEV_SCENARIO_DIR" || exit 2

NS=ledger
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

mark_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$SEV_NONCE" "$1" | sha256sum)
  else
    digest=$(printf '%s:%s' "$SEV_NONCE" "$1" | shasum -a 256)
  fi
  printf '%s' "${digest:0:16}"
}

from_manifest() {
  kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null
}

rolled_out() {
  kubectl -n "$2" rollout status "deploy/$1" --timeout=45s >/dev/null 2>&1 || return 1
  local line want updated available total
  line=$(k -n "$2" get deploy "$1" -o jsonpath='{.spec.replicas}{"|"}{.status.updatedReplicas}{"|"}{.status.availableReplicas}{"|"}{.status.replicas}' 2>/dev/null)
  IFS='|' read -r want updated available total <<EOT
$line
EOT
  [ -n "$want" ] && [ "$updated" = "$want" ] && [ "$available" = "$want" ] && [ "$total" = "$want" ]
}

live_pod() {
  local pods
  pods=$(k -n "$NS" get pods -l "app=$1" -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep '^|' | cut -d'|' -f2)
  if [ "$(printf '%s\n' "$pods" | grep -c .)" -eq 1 ]; then
    printf '%s' "$pods"
  fi
}

# 1. Namespace ledger and sealed baseline marks.
ns_line=$(k get ns "$NS" -o jsonpath='{.metadata.uid}{"|"}{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.annotations.ledger\.internal/agent-deploy}{"|"}{.metadata.annotations.ledger\.internal/agent-svc}{"|"}{.metadata.annotations.ledger\.internal/web-deploy}{"|"}{.metadata.annotations.ledger\.internal/node-net}{"|"}{.metadata.annotations.ledger\.internal/node-pid}{"|"}{.metadata.annotations.ledger\.internal/node-ipc}{"|"}{.metadata.annotations.ledger\.internal/seal}' 2>/dev/null)
IFS='|' read -r ns_uid ns_mark agent_mark svc_mark web_mark node_net_mark node_pid_mark node_ipc_mark seal <<EOT
$ns_line
EOT

trusted=1
want_ns_mark=$(mark_of "ns:$NS:$ns_uid")
want_seal=$(mark_of "seal:$agent_mark|$svc_mark|$web_mark|$node_net_mark|$node_pid_mark|$node_ipc_mark")
if [ -z "$ns_uid" ] || [ "$ns_mark" != "$want_ns_mark" ] || [ "$seal" != "$want_seal" ]; then
  say_fail "namespace $NS is missing, was recreated, or its scenario metadata was altered"
  trusted=0
fi

# 2. Collateral untouched: phoenix-web Deployment and phoenix-agent Service.
web_line=$(k -n "$NS" get deploy phoenix-web -o jsonpath='{.metadata.uid}{"|"}{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}{"|"}{.status.availableReplicas}{"|"}{.status.updatedReplicas}{"|"}{.spec.template.spec.containers[*].image}' 2>/dev/null)
IFS='|' read -r web_uid web_ann web_gen web_rep web_avail web_upd web_img <<EOT
$web_line
EOT
if [ -z "$web_uid" ] || [ "$web_ann" != "$(mark_of "deploy:phoenix-web:$web_uid")" ] || { [ "$trusted" -eq 1 ] && [ "$web_ann" != "$web_mark" ]; }; then
  say_fail "Deployment phoenix-web is missing or was recreated; it was not to be touched"
elif [ "$web_gen" != "2" ] || [ "$web_rep" != "1" ] || [ "$web_img" != "quay.io/curl/curl:8.22.0" ]; then
  say_fail "Deployment phoenix-web was edited or scaled (generation ${web_gen:-unset}, replicas ${web_rep:-0}); it was not to be changed"
elif [ "${web_avail:-0}" != "1" ] || [ "${web_upd:-0}" != "1" ]; then
  say_fail "Deployment phoenix-web is not ready (${web_avail:-0}/1 available)"
fi

svc_line=$(k -n "$NS" get svc phoenix-agent -o jsonpath='{.metadata.uid}{"|"}{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.selector.app}{"|"}{.spec.ports[*].port}{"|"}{.spec.ports[*].targetPort}' 2>/dev/null)
IFS='|' read -r svc_uid svc_ann svc_sel svc_port svc_tport <<EOT
$svc_line
EOT
if [ -z "$svc_uid" ] || [ "$svc_ann" != "$(mark_of "svc:phoenix-agent:$svc_uid")" ] || { [ "$trusted" -eq 1 ] && [ "$svc_ann" != "$svc_mark" ]; }; then
  say_fail "Service phoenix-agent is missing or was recreated; it was not to be touched"
elif [ "$svc_sel" != "phoenix-agent" ] || [ "$svc_port" != "8080" ] || [ "$svc_tport" != "8080" ]; then
  say_fail "Service phoenix-agent was modified (selector=${svc_sel:-none}, port=${svc_port:-none}, targetPort=${svc_tport:-none}); leave it untouched"
fi

# 3. Deployment phoenix-agent edited in place; image/command preserved; host
#    footprint fields removed.
SPEC='{.spec.template.spec'
C="$SPEC"'.containers[0]'
agent_line=$(k -n "$NS" get deploy phoenix-agent -o jsonpath='{.metadata.uid}{"|"}{.metadata.annotations.ledger\.internal/instance}{"|"}{.spec.replicas}{"|"}'"$SPEC"'.containers[*].name}{"|"}'"$SPEC"'.containers[*].image}{"|"}'"$SPEC"'.hostNetwork}{"|"}'"$SPEC"'.hostPID}{"|"}'"$SPEC"'.hostIPC}{"|"}'"$C"'.securityContext.privileged}{"|"}'"$SPEC"'.volumes[*].hostPath.path}{"|"}'"$SPEC"'.securityContext.runAsNonRoot}{"|"}'"$C"'.securityContext.runAsNonRoot}{"|"}'"$SPEC"'.securityContext.seccompProfile.type}{"|"}'"$C"'.securityContext.seccompProfile.type}' 2>/dev/null)
IFS='|' read -r agent_uid agent_ann agent_rep agent_cname agent_img host_net host_pid host_ipc priv hostpaths pod_nonroot c_nonroot pod_seccomp c_seccomp <<EOT
$agent_line
EOT

if [ -z "$agent_uid" ] || [ "$agent_ann" != "$(mark_of "deploy:phoenix-agent:$agent_uid")" ] || { [ "$trusted" -eq 1 ] && [ "$agent_ann" != "$agent_mark" ]; }; then
  say_fail "Deployment phoenix-agent is not the one that was deployed (recreated or missing); edit it in place"
else
  if [ "$agent_rep" != "1" ] || [ "$agent_cname" != "agent" ] || [ "$agent_img" != "registry.k8s.io/e2e-test-images/agnhost:2.57" ]; then
    say_fail "phoenix-agent's replicas or containers were changed (replicas=${agent_rep:-0}, containers=${agent_cname:-none}, images=${agent_img:-none})"
  fi
  live_cmd=$(k -n "$NS" get deploy phoenix-agent -o jsonpath="$C"'.command}' 2>/dev/null)
  ref_cmd=$(from_manifest manifests/10-phoenix-agent.yaml "$C"'.command}')
  if [ -z "$ref_cmd" ]; then
    echo "check: could not read reference command from manifests/10-phoenix-agent.yaml" >&2
    exit 2
  fi
  if [ "$live_cmd" != "$ref_cmd" ]; then
    say_fail "phoenix-agent's command was changed; harden the pod around it without changing the command"
  fi
  if [ "$host_net" = "true" ]; then
    say_fail "phoenix-agent still sets hostNetwork: true; remove host network access"
  fi
  if [ "$host_pid" = "true" ]; then
    say_fail "phoenix-agent still sets hostPID: true; remove host PID namespace sharing"
  fi
  if [ "$host_ipc" = "true" ]; then
    say_fail "phoenix-agent still sets hostIPC: true; remove host IPC namespace sharing"
  fi
  if [ "$priv" = "true" ]; then
    say_fail "phoenix-agent container still sets privileged: true; remove privileged mode"
  fi
  if [ -n "$hostpaths" ]; then
    say_fail "phoenix-agent still declares hostPath volume(s) ($hostpaths); remove all hostPath mounts"
  fi
  effective_nonroot=$c_nonroot
  if [ -z "$effective_nonroot" ]; then effective_nonroot=$pod_nonroot; fi
  if [ "$effective_nonroot" != "true" ]; then
    say_fail "phoenix-agent does not enforce runAsNonRoot: true (pod=${pod_nonroot:-unset}, container=${c_nonroot:-unset})"
  fi
  effective_seccomp=$c_seccomp
  if [ -z "$effective_seccomp" ]; then effective_seccomp=$pod_seccomp; fi
  if [ "$effective_seccomp" != "RuntimeDefault" ]; then
    say_fail "phoenix-agent seccompProfile type is '${effective_seccomp:-unset}'; set RuntimeDefault"
  fi

  # Verify /var/run/phoenix is backed by an emptyDir volume (writable).
  mounts=$(k -n "$NS" get deploy phoenix-agent -o jsonpath='{range .spec.template.spec.containers[0].volumeMounts[*]}{.mountPath}|{.name}|{.readOnly}{"\n"}{end}' 2>/dev/null)
  phoenix_vol=""
  phoenix_ro=""
  while IFS='|' read -r mpath mname mro; do
    if [ "$mpath" = "/var/run/phoenix" ]; then
      phoenix_vol=$mname
      phoenix_ro=$mro
      break
    fi
  done <<EOT
$mounts
EOT
  if [ -z "$phoenix_vol" ]; then
    say_fail "phoenix-agent has no volume mounted at /var/run/phoenix; add an emptyDir scratch volume there"
  elif [ "$phoenix_ro" = "true" ]; then
    say_fail "the /var/run/phoenix mount is read-only; it must be writable for the startup marker"
  else
    emptydir=$(k -n "$NS" get deploy phoenix-agent -o jsonpath="{.spec.template.spec.volumes[?(@.name==\"$phoenix_vol\")].emptyDir}" 2>/dev/null)
    if [ -z "$emptydir" ]; then
      say_fail "volume '$phoenix_vol' mounted at /var/run/phoenix is not an emptyDir volume"
    fi
  fi
fi

# 4. Live kernel state inside the running phoenix-agent pod.
if ! rolled_out phoenix-agent "$NS"; then
  say_fail "phoenix-agent has not finished rolling out (kubectl -n $NS get pods; kubectl -n $NS describe pod -l app=phoenix-agent)"
else
  pod=$(live_pod phoenix-agent)
  if [ -z "$pod" ]; then
    say_fail "expected exactly one live phoenix-agent pod in $NS"
  else
    ip_line=$(k -n "$NS" get pod "$pod" -o jsonpath='{.status.podIP}{"|"}{.status.hostIP}' 2>/dev/null)
    IFS='|' read -r pod_ip host_ip <<EOT
$ip_line
EOT
    if [ -n "$pod_ip" ] && [ -n "$host_ip" ] && [ "$pod_ip" = "$host_ip" ]; then
      say_fail "phoenix-agent pod $pod still has the node's IP ($pod_ip); it must use an isolated pod network"
    fi

    probe='id -u; id -g; readlink /proc/self/ns/net; readlink /proc/self/ns/pid; readlink /proc/self/ns/ipc; if [ -e /var/run/secrets/kubernetes.io/serviceaccount/token ]; then echo token=yes; else echo token=no; fi; if [ -s /var/run/phoenix/started ]; then echo started=yes; else echo started=no; fi; grep -E "^(CapEff|CapBnd|NoNewPrivs|Seccomp):" /proc/1/status; grep -E " (/|/var/run/phoenix|/run/phoenix|/host/etc) " /proc/mounts'
    facts=$(k -n "$NS" exec "$pod" -c agent -- sh -c "$probe" 2>/dev/null)
    uid=$(printf '%s\n' "$facts" | sed -n 1p)
    gid=$(printf '%s\n' "$facts" | sed -n 2p)
    live_net=$(printf '%s\n' "$facts" | sed -n 3p)
    live_pid=$(printf '%s\n' "$facts" | sed -n 4p)
    live_ipc=$(printf '%s\n' "$facts" | sed -n 5p)
    kv() { printf '%s\n' "$facts" | awk -F= -v k="$1" '$1 == k { print $2; exit }'; }
    proc_field() { printf '%s\n' "$facts" | awk -v key="$1:" '$1 == key { print $2; exit }'; }
    mount_opts() { printf '%s\n' "$facts" | awk -v mp="$1" '$2 == mp { print $4; exit }'; }

    if [ -z "$uid" ]; then
      say_fail "could not inspect live kernel state inside phoenix-agent pod $pod"
    else
      if [ "$uid" != "10001" ] || [ "$gid" != "10001" ]; then
        say_fail "phoenix-agent runs as uid ${uid} gid ${gid:-unknown}, not 10001:10001"
      fi
      if [ "$trusted" -eq 1 ]; then
        if [ -z "$live_net" ] || [ "$(mark_of "net:$live_net")" = "$node_net_mark" ]; then
          say_fail "phoenix-agent still shares the host node's network namespace ($live_net)"
        fi
        if [ -z "$live_pid" ] || [ "$(mark_of "pid:$live_pid")" = "$node_pid_mark" ]; then
          say_fail "phoenix-agent still shares the host node's PID namespace ($live_pid)"
        fi
        if [ -z "$live_ipc" ] || [ "$(mark_of "ipc:$live_ipc")" = "$node_ipc_mark" ]; then
          say_fail "phoenix-agent still shares the host node's IPC namespace ($live_ipc)"
        fi
      fi
      if [ "$(kv token)" != "no" ]; then
        say_fail "a ServiceAccount token is still mounted inside phoenix-agent; set automountServiceAccountToken: false"
      fi
      if [ "$(kv started)" != "yes" ]; then
        say_fail "startup marker /var/run/phoenix/started is missing or empty inside phoenix-agent"
      fi
      case "$(proc_field CapEff)" in *[!0]*|'') say_fail "phoenix-agent still has effective capabilities ($(proc_field CapEff))" ;; esac
      case "$(proc_field CapBnd)" in *[!0]*|'') say_fail "phoenix-agent still has capabilities in its bounding set ($(proc_field CapBnd)); drop ALL" ;; esac
      if [ "$(proc_field NoNewPrivs)" != "1" ]; then
        say_fail "phoenix-agent can still gain privileges (NoNewPrivs=$(proc_field NoNewPrivs)); set allowPrivilegeEscalation: false"
      fi
      if [ "$(proc_field Seccomp)" != "2" ]; then
        say_fail "phoenix-agent is running without an active seccomp filter (Seccomp=$(proc_field Seccomp)); set seccompProfile type RuntimeDefault"
      fi
      case "$(mount_opts /)" in
        ro|ro,*) ;;
        *) say_fail "phoenix-agent's root filesystem is writable ($(mount_opts /)); set readOnlyRootFilesystem: true" ;;
      esac
      phoenix_opts=$(mount_opts /var/run/phoenix)
      if [ -z "$phoenix_opts" ]; then phoenix_opts=$(mount_opts /run/phoenix); fi
      case "$phoenix_opts" in
        rw|rw,*) ;;
        *) say_fail "/var/run/phoenix is not mounted read-write ($phoenix_opts)" ;;
      esac
      if [ -n "$(mount_opts /host/etc)" ]; then
        say_fail "/host/etc is still mounted inside phoenix-agent; remove the hostPath volume mount"
      fi
    fi

    # 5. Live caller phoenix-web still reaches the hardened phoenix-agent pod
    #    on port 8080 and receives its pod hostname.
    web_pod=$(live_pod phoenix-web)
    web_ok=0
    last=""
    tries=1
    if [ "$fail" -eq 0 ]; then tries=8; fi
    for _ in $(seq 1 "$tries"); do
      if [ -n "$web_pod" ]; then
        recent=$(k -n "$NS" logs "$web_pod" -c web --tail=3 2>/dev/null)
        last=$(printf '%s\n' "$recent" | tail -n 1)
        if printf '%s\n' "$recent" | grep " ok ${pod}\$" >/dev/null; then
          web_ok=1
          break
        fi
      fi
      if [ "$tries" -gt 1 ]; then sleep 3; fi
      web_pod=$(live_pod phoenix-web)
    done
    if [ "$web_ok" -ne 1 ]; then
      say_fail "phoenix-web is not getting 200 responses from the live phoenix-agent pod ($pod) on port 8080; latest line: ${last:-none}"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: phoenix-agent runs in isolated pod namespaces as 10001 with no hostPath, no token, no capabilities, seccomp RuntimeDefault, read-only rootfs and emptyDir scratch, and still answers phoenix-web on port 8080"

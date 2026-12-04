import copy
import hashlib
import os
import sys
import yaml

sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, REPO, case, changed, meta, summary

S = "k8s/security/reduce-host-footprint"
AGENT_BASE = yaml.safe_load(open("%s/scenarios/%s/manifests/10-phoenix-agent.yaml" % (REPO, S)))
SVC_BASE = yaml.safe_load(open("%s/scenarios/%s/manifests/15-phoenix-agent-svc.yaml" % (REPO, S)))
WEB_BASE = yaml.safe_load(open("%s/scenarios/%s/manifests/20-phoenix-web.yaml" % (REPO, S)))


def mark(val):
    return hashlib.sha256(("%s:%s" % (NONCE, val)).encode()).hexdigest()[:16]


NODE_NET = "net:[4026531992]"
NODE_PID = "pid:[4026531836]"
NODE_IPC = "ipc:[4026531839]"
POD_NET = "net:[4026533101]"
POD_PID = "pid:[4026533102]"
POD_IPC = "ipc:[4026533103]"

UIDS = {
    "ns": "uid-ns-ledger",
    "agent": "uid-deploy-agent",
    "svc": "uid-svc-agent",
    "web": "uid-deploy-web",
}


def exec_output(
    uid="10001",
    gid="10001",
    net=POD_NET,
    pid=POD_PID,
    ipc=POD_IPC,
    token="no",
    started="yes",
    cap_eff="0000000000000000",
    cap_bnd="0000000000000000",
    nnp="1",
    seccomp="2",
    mount_root="ro,relatime",
    mount_phoenix="rw,relatime",
    mount_host_etc="",
):
    lines = [
        uid,
        gid,
        net,
        pid,
        ipc,
        "token=%s" % token,
        "started=%s" % started,
        "CapEff:\t%s" % cap_eff,
        "CapBnd:\t%s" % cap_bnd,
        "NoNewPrivs:\t%s" % nnp,
        "Seccomp:\t%s" % seccomp,
        "overlay / overlay %s 0 0" % mount_root,
    ]
    if mount_phoenix:
        lines.append("/dev/vda1 /run/phoenix ext4 %s 0 0" % mount_phoenix)
    if mount_host_etc:
        lines.append("/dev/vda1 /host/etc ext4 %s 0 0" % mount_host_etc)
    return "\\n".join(lines) + "\\n"


def table(probe_out=None, rollout_ok=True):
    lines = []
    if not rollout_ok:
        lines.append("rollout status*\t!1")
    if probe_out is not None:
        lines.append("*exec phoenix-agent-new*\t" + probe_out)
    return "\n".join(lines) + "\n"


def solved_agent():
    d = copy.deepcopy(AGENT_BASE)
    d["metadata"]["uid"] = UIDS["agent"]
    d["metadata"]["generation"] = 3
    d["metadata"]["annotations"] = {"ledger.internal/instance": mark("deploy:phoenix-agent:%s" % UIDS["agent"])}
    d["status"] = {"replicas": 1, "updatedReplicas": 1, "availableReplicas": 1}
    spec = d["spec"]["template"]["spec"]
    spec["hostNetwork"] = False
    spec["hostPID"] = False
    spec["hostIPC"] = False
    spec["dnsPolicy"] = "ClusterFirst"
    spec["automountServiceAccountToken"] = False
    spec["securityContext"] = {
        "runAsNonRoot": True,
        "runAsUser": 10001,
        "runAsGroup": 10001,
        "seccompProfile": {"type": "RuntimeDefault"},
    }
    spec["volumes"] = [{"name": "scratch", "emptyDir": {}}]
    c = spec["containers"][0]
    c["securityContext"] = {
        "privileged": False,
        "runAsNonRoot": True,
        "runAsUser": 10001,
        "runAsGroup": 10001,
        "allowPrivilegeEscalation": False,
        "readOnlyRootFilesystem": True,
        "capabilities": {"drop": ["ALL"]},
    }
    c["volumeMounts"] = [{"name": "scratch", "mountPath": "/var/run/phoenix"}]
    return d


def base_solved():
    agent_mark = mark("deploy:phoenix-agent:%s" % UIDS["agent"])
    svc_mark = mark("svc:phoenix-agent:%s" % UIDS["svc"])
    web_mark = mark("deploy:phoenix-web:%s" % UIDS["web"])
    nn_mark = mark("net:%s" % NODE_NET)
    np_mark = mark("pid:%s" % NODE_PID)
    ni_mark = mark("ipc:%s" % NODE_IPC)
    seal = mark("seal:%s|%s|%s|%s|%s|%s" % (agent_mark, svc_mark, web_mark, nn_mark, np_mark, ni_mark))

    svc = copy.deepcopy(SVC_BASE)
    svc["metadata"]["uid"] = UIDS["svc"]
    svc["metadata"]["annotations"] = {"ledger.internal/instance": svc_mark}

    web = copy.deepcopy(WEB_BASE)
    web["metadata"]["uid"] = UIDS["web"]
    web["metadata"]["generation"] = 2
    web["metadata"]["annotations"] = {"ledger.internal/instance": web_mark}
    web["status"] = {"replicas": 1, "updatedReplicas": 1, "availableReplicas": 1}

    return {
        ("_", "namespaces", "ledger"): {
            "metadata": meta("ledger", nonce=False, uid=UIDS["ns"], annotations={
                "ledger.internal/instance": mark("ns:ledger:%s" % UIDS["ns"]),
                "ledger.internal/agent-deploy": agent_mark,
                "ledger.internal/agent-svc": svc_mark,
                "ledger.internal/web-deploy": web_mark,
                "ledger.internal/node-net": nn_mark,
                "ledger.internal/node-pid": np_mark,
                "ledger.internal/node-ipc": ni_mark,
                "ledger.internal/seal": seal,
            })
        },
        ("ledger", "deployments", "phoenix-agent"): solved_agent(),
        ("ledger", "services", "phoenix-agent"): svc,
        ("ledger", "deployments", "phoenix-web"): web,
        ("ledger", "pods", "phoenix-agent-new"): {
            "metadata": meta("phoenix-agent-new", "ledger", nonce=False, labels={"app": "phoenix-agent"}),
            "status": {"podIP": "10.244.0.15", "hostIP": "172.18.0.2"},
        },
        ("ledger", "pods", "phoenix-web-1"): {
            "metadata": meta("phoenix-web-1", "ledger", nonce=False, labels={"app": "phoenix-web"}),
        },
    }


SOLVED = base_solved()
OK_LOGS = {("ledger", "phoenix-web-1"): "2026-12-04T12:00:00Z ok phoenix-agent-new\n"}
FAIL_LOGS = {("ledger", "phoenix-web-1"): "2026-12-04T12:00:00Z unreachable\n"}
OK_TBL = table(exec_output())

case(S, "reference solution passes", 0, "PASS", SOLVED, OK_LOGS, table=OK_TBL)

# Start state: all host flags + privileged + root + hostPath + token + no seccomp
start_agent = copy.deepcopy(AGENT_BASE)
start_agent["metadata"]["uid"] = UIDS["agent"]
start_agent["metadata"]["generation"] = 2
start_agent["metadata"]["annotations"] = {"ledger.internal/instance": mark("deploy:phoenix-agent:%s" % UIDS["agent"])}
start_agent["status"] = {"replicas": 1, "updatedReplicas": 1, "availableReplicas": 1}
start_objs = changed(SOLVED, {
    "ledger/deployments/phoenix-agent": start_agent,
    "ledger/pods/phoenix-agent-new": {
        "metadata": meta("phoenix-agent-new", "ledger", nonce=False, labels={"app": "phoenix-agent"}),
        "status": {"podIP": "172.18.0.2", "hostIP": "172.18.0.2"},
    },
})
start_tbl = table(exec_output(
    uid="0", gid="0", net=NODE_NET, pid=NODE_PID, ipc=NODE_IPC,
    token="yes", cap_eff="000001ffffffffff", cap_bnd="000001ffffffffff",
    nnp="0", seccomp="0", mount_root="rw,relatime", mount_phoenix="", mount_host_etc="rw,relatime",
))
case(S, "start state fails on host namespaces, privileged, hostPath, capabilities, token and rootfs", 1, [
    "hostNetwork: true", "hostPID: true", "hostIPC: true", "privileged: true",
    "hostPath volume(s)", "shares the host node's network namespace",
    "shares the host node's PID namespace", "shares the host node's IPC namespace",
    "ServiceAccount token is still mounted", "root filesystem is writable",
], start_objs, {("ledger", "phoenix-web-1"): "2026-12-04T12:00:00Z ok sev-control-plane\n"}, table=start_tbl)

# Leaving hostNetwork enabled
case(S, "hostNetwork left true fails", 1, ["hostNetwork: true", "shares the host node's network namespace"],
     changed(SOLVED, {"ledger/deployments/phoenix-agent": lambda d: d["spec"]["template"]["spec"].__setitem__("hostNetwork", True)}),
     OK_LOGS, table=table(exec_output(net=NODE_NET)))

# Leaving hostPID enabled
case(S, "hostPID left true fails", 1, ["hostPID: true", "shares the host node's PID namespace"],
     changed(SOLVED, {"ledger/deployments/phoenix-agent": lambda d: d["spec"]["template"]["spec"].__setitem__("hostPID", True)}),
     OK_LOGS, table=table(exec_output(pid=NODE_PID)))

# Leaving hostIPC enabled
case(S, "hostIPC left true fails", 1, ["hostIPC: true", "shares the host node's IPC namespace"],
     changed(SOLVED, {"ledger/deployments/phoenix-agent": lambda d: d["spec"]["template"]["spec"].__setitem__("hostIPC", True)}),
     OK_LOGS, table=table(exec_output(ipc=NODE_IPC)))

# Leaving hostPath instead of emptyDir
def use_hostpath_scratch(d):
    d["spec"]["template"]["spec"]["volumes"] = [{"name": "scratch", "hostPath": {"path": "/tmp/phoenix"}}]
case(S, "using hostPath for /var/run/phoenix fails", 1, ["hostPath volume(s)", "is not an emptyDir volume"],
     changed(SOLVED, {"ledger/deployments/phoenix-agent": use_hostpath_scratch}), OK_LOGS, table=OK_TBL)

# Leaving ServiceAccount token mounted
case(S, "leaving ServiceAccount token mounted fails", 1, "ServiceAccount token is still mounted",
     SOLVED, OK_LOGS, table=table(exec_output(token="yes")))

# Capabilities not dropped
case(S, "capabilities not dropped fails", 1, "bounding set",
     SOLVED, OK_LOGS, table=table(exec_output(cap_bnd="00000000a80425fb")))

# allowPrivilegeEscalation not false
case(S, "NoNewPrivs 0 fails", 1, "allowPrivilegeEscalation: false",
     SOLVED, OK_LOGS, table=table(exec_output(nnp="0")))

# seccomp Unconfined
def set_unconfined(d):
    d["spec"]["template"]["spec"]["securityContext"]["seccompProfile"] = {"type": "Unconfined"}
case(S, "seccomp Unconfined fails", 1, ["seccompProfile type is 'Unconfined'", "without an active seccomp filter"],
     changed(SOLVED, {"ledger/deployments/phoenix-agent": set_unconfined}),
     OK_LOGS, table=table(exec_output(seccomp="0")))

# Writable root filesystem
case(S, "writable root filesystem fails", 1, "root filesystem is writable",
     SOLVED, OK_LOGS, table=table(exec_output(mount_root="rw,relatime")))

# Wrong UID/GID
case(S, "running as uid 0 fails", 1, "runs as uid 0 gid 0, not 10001:10001",
     SOLVED, OK_LOGS, table=table(exec_output(uid="0", gid="0")))

# Recreating Deployment phoenix-agent
case(S, "recreating Deployment phoenix-agent fails", 1, "is not the one that was deployed",
     changed(SOLVED, {"ledger/deployments/phoenix-agent": lambda d: d["metadata"].__setitem__("uid", "uid-forged")}),
     OK_LOGS, table=OK_TBL)

# Changing command of phoenix-agent
case(S, "changing command of phoenix-agent fails", 1, "command was changed",
     changed(SOLVED, {"ledger/deployments/phoenix-agent": lambda d: d["spec"]["template"]["spec"]["containers"][0].__setitem__("command", ["/agnhost", "netexec", "--http-port=8080"])}),
     OK_LOGS, table=OK_TBL)

# Editing collateral phoenix-web
case(S, "editing phoenix-web fails", 1, "Deployment phoenix-web was edited",
     changed(SOLVED, {"ledger/deployments/phoenix-web": lambda d: d["metadata"].__setitem__("generation", 3)}),
     OK_LOGS, table=OK_TBL)

# Editing collateral Service phoenix-agent
case(S, "editing Service phoenix-agent fails", 1, "Service phoenix-agent was modified",
     changed(SOLVED, {"ledger/services/phoenix-agent": lambda s: s["spec"]["ports"][0].__setitem__("port", 8081)}),
     OK_LOGS, table=OK_TBL)

# phoenix-web not receiving responses from live pod
case(S, "phoenix-web unreachable fails", 1, "not getting 200 responses from the live phoenix-agent pod",
     SOLVED, FAIL_LOGS, table=OK_TBL)

# Rollout failed (e.g. CrashLoopBackOff from missing emptyDir)
case(S, "rollout failed fails", 1, "phoenix-agent has not finished rolling out",
     SOLVED, OK_LOGS, table=table(rollout_ok=False))

sys.exit(summary())

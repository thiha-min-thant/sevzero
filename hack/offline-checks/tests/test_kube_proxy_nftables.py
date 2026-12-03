import hashlib
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/networking/kube-proxy-nftables"

KP_IMAGE = "registry.k8s.io/kube-proxy:v1.37.0"
KP_CMD = ["/usr/local/bin/kube-proxy", "--config=/var/lib/kube-proxy/config.conf", "--hostname-override=$(NODE_NAME)"]
KP_SPEC_STR = '%s|["/usr/local/bin/kube-proxy","--config=/var/lib/kube-proxy/config.conf","--hostname-override=$(NODE_NAME)"]|' % KP_IMAGE
KP_SPEC_HASH = hashlib.sha256((NONCE + ":" + KP_SPEC_STR).encode()).hexdigest()
INIT_POD_UID = "11111111-1111-1111-1111-111111111111"
NEW_POD_UID = "22222222-2222-2222-2222-222222222222"
INIT_POD_HASH = hashlib.sha256((NONCE + ":" + INIT_POD_UID).encode()).hexdigest()


def deploy(name, replicas, generation=2, nonce=True):
    return {
        "metadata": meta(name, "ledger", nonce=nonce, generation=generation),
        "spec": {"replicas": replicas},
    }


def svc(name, typ, port=8080, node_port=None, nonce=True, selector=None):
    p = {"protocol": "TCP", "port": port, "targetPort": port}
    if node_port is not None:
        p["nodePort"] = node_port
    return {
        "metadata": meta(name, "ledger", nonce=nonce),
        "spec": {"type": typ, "selector": selector or {"app": "phoenix-api"}, "ports": [p]},
    }


def kp_cm(mode_line="mode: nftables", nonce=True, kubeconfig="apiVersion: v1\nkind: Config\n", kind_line="kind: KubeProxyConfiguration"):
    conf = "apiVersion: kubeproxy.config.k8s.io/v1alpha1\n%s\n%s\n" % (kind_line, mode_line)
    data = {"config.conf": conf}
    if kubeconfig is not None:
        data["kubeconfig.conf"] = kubeconfig
    return {"metadata": meta("kube-proxy", "kube-system", nonce=nonce), "data": data}


def kp_ds(nonce=True, image=KP_IMAGE, cmd=None, args=None, cm_name="kube-proxy", desired=1, updated=1, ready=1, current=1):
    container = {"name": "kube-proxy", "image": image, "command": cmd if cmd is not None else list(KP_CMD)}
    if args is not None:
        container["args"] = args
    return {
        "metadata": meta("kube-proxy", "kube-system", nonce=nonce),
        "spec": {
            "template": {
                "spec": {
                    "containers": [container],
                    "volumes": [{"name": "kube-proxy", "configMap": {"name": cm_name}}],
                }
            }
        },
        "status": {
            "desiredNumberScheduled": desired,
            "updatedNumberScheduled": updated,
            "numberReady": ready,
            "currentNumberScheduled": current,
        },
    }


def kp_pod(name="kube-proxy-new11", uid=NEW_POD_UID, phase="Running", ready=True, deleting=False):
    m = meta(name, "kube-system", nonce=False, labels={"k8s-app": "kube-proxy"}, uid=uid)
    if deleting:
        m["deletionTimestamp"] = "2026-12-03T17:00:00Z"
    return {
        "metadata": m,
        "status": {"phase": phase, "containerStatuses": [{"name": "kube-proxy", "ready": ready}]},
    }


solved = {
    ("_", "namespaces", "ledger"): {
        "metadata": meta(
            "ledger",
            nonce=False,
            annotations={
                "ledger.internal/kube-proxy-spec": KP_SPEC_HASH,
                "ledger.internal/initial-kp-pod": INIT_POD_HASH,
            },
        )
    },
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api", 2),
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web", 1),
    ("ledger", "services", "phoenix-api"): svc("phoenix-api", "ClusterIP"),
    ("ledger", "services", "phoenix-api-partner"): svc("phoenix-api-partner", "NodePort", node_port=30080),
    ("kube-system", "configmaps", "kube-proxy"): kp_cm(),
    ("kube-system", "daemonsets", "kube-proxy"): kp_ds(),
    ("kube-system", "pods", "kube-proxy-new11"): kp_pod(),
}

ok_web = (
    "2026-12-03T17:00:01Z clusterip=ok(phoenix-api-7b8c-a1) nodeport=ok(phoenix-api-7b8c-b2)\n"
    "2026-12-03T17:00:03Z clusterip=ok(phoenix-api-7b8c-b2) nodeport=ok(phoenix-api-7b8c-a1)\n"
    "2026-12-03T17:00:05Z clusterip=ok(phoenix-api-7b8c-a1) nodeport=ok(phoenix-api-7b8c-a1)\n"
)
ok_kp_log = 'I1203 17:00:00.123 1 server_linux.go:231] "Using nftables Proxier"\n'
ok_logs = {
    ("ledger", "deploy/phoenix-web"): ok_web,
    ("kube-system", "kube-proxy-new11"): ok_kp_log,
}
ok_nft = (
    "exec * nft list table ip kube-proxy\t"
    "table ip kube-proxy {\\n"
    "  elements = { 10.96.2.121 . tcp . 8080 : goto service-AAA-ledger/phoenix-api/tcp/ }\\n"
    "  elements = { 10.96.3.122 . tcp . 8080 : goto service-BBB-ledger/phoenix-api-partner/tcp/ }\\n"
    "  elements = { tcp . 30080 : goto external-BBB-ledger/phoenix-api-partner/tcp/ }\\n"
    "}\\n"
)

case(S, "the reference solution", 0, "PASS: kube-proxy runs in nftables mode", solved, ok_logs, table=ok_nft)

case(
    S,
    "quoted mode: \"nftables\" in config.conf",
    0,
    "PASS:",
    changed(solved, {"kube-system/configmaps/kube-proxy": kp_cm(mode_line='mode: "nftables"')}),
    ok_logs,
    table=ok_nft,
)

start_objs = changed(
    solved,
    {
        "kube-system/configmaps/kube-proxy": kp_cm(mode_line="mode: iptables"),
        "kube-system/pods/kube-proxy-new11": None,
        "kube-system/pods/kube-proxy-old00": kp_pod(name="kube-proxy-old00", uid=INIT_POD_UID),
    },
)
start_logs = {
    ("ledger", "deploy/phoenix-web"): ok_web,
    ("kube-system", "kube-proxy-old00"): 'I1203 16:50:00.123 1 server_linux.go:144] "Using iptables Proxier"\n',
}
case(
    S,
    "the start state (iptables mode)",
    1,
    "has mode 'iptables'; set mode to nftables",
    start_objs,
    start_logs,
    table="exec * nft list table ip kube-proxy\t!1\n",
)

case(
    S,
    "ConfigMap edited to nftables without restarting kube-proxy pod",
    1,
    "still the original pod from before the change; restart DaemonSet kube-proxy",
    changed(
        solved,
        {
            "kube-system/pods/kube-proxy-new11": None,
            "kube-system/pods/kube-proxy-old00": kp_pod(name="kube-proxy-old00", uid=INIT_POD_UID),
        },
    ),
    start_logs,
    table="exec * nft list table ip kube-proxy\t!1\n",
)

case(
    S,
    "mode set to ipvs instead of nftables",
    1,
    "has mode 'ipvs'; set mode to nftables",
    changed(solved, {"kube-system/configmaps/kube-proxy": kp_cm(mode_line="mode: ipvs")}),
    ok_logs,
    table=ok_nft,
)

case(
    S,
    "duplicate mode lines in config.conf",
    1,
    "has 2 mode: entries",
    changed(solved, {"kube-system/configmaps/kube-proxy": kp_cm(mode_line="mode: iptables\nmode: nftables")}),
    ok_logs,
    table=ok_nft,
)

case(
    S,
    "ConfigMap kube-proxy recreated without nonce",
    1,
    "ConfigMap kube-proxy in kube-system was recreated",
    changed(solved, {"kube-system/configmaps/kube-proxy": kp_cm(nonce=False)}),
    ok_logs,
    table=ok_nft,
)

case(
    S,
    "ConfigMap kube-proxy missing kubeconfig.conf",
    1,
    'missing data["kubeconfig.conf"]',
    changed(solved, {"kube-system/configmaps/kube-proxy": kp_cm(kubeconfig=None)}),
    ok_logs,
    table=ok_nft,
)

case(
    S,
    "DaemonSet kube-proxy given --proxy-mode=nftables CLI flag",
    1,
    "image, command, or args were changed",
    changed(solved, {"kube-system/daemonsets/kube-proxy": kp_ds(cmd=KP_CMD + ["--proxy-mode=nftables"])}),
    ok_logs,
    table=ok_nft,
)

case(
    S,
    "DaemonSet kube-proxy mounts different ConfigMap",
    1,
    "no longer mounts ConfigMap kube-proxy",
    changed(solved, {"kube-system/daemonsets/kube-proxy": kp_ds(cm_name="custom-proxy")}),
    ok_logs,
    table=ok_nft,
)

case(
    S,
    "DaemonSet kube-proxy not ready",
    1,
    "not fully rolled out and Ready",
    changed(solved, {"kube-system/daemonsets/kube-proxy": kp_ds(ready=0)}),
    ok_logs,
    table=ok_nft,
)

case(
    S,
    "new pod logs still show iptables proxier",
    1,
    "still started with the iptables proxier",
    solved,
    {
        ("ledger", "deploy/phoenix-web"): ok_web,
        ("kube-system", "kube-proxy-new11"): 'I1203 17:00:00.123 1 server_linux.go:144] "Using iptables Proxier"\n',
    },
    table=ok_nft,
)

case(
    S,
    "nftables table ip kube-proxy missing Services",
    1,
    "nftables table ip kube-proxy in kube-proxy-new11 does not contain live rules",
    solved,
    ok_logs,
    table="exec * nft list table ip kube-proxy\t!1\n",
)

case(
    S,
    "phoenix-web NodePort probes failing",
    1,
    "did not all succeed on both ClusterIP and NodePort 30080",
    solved,
    {
        ("ledger", "deploy/phoenix-web"): "2026-12-03T17:00:01Z clusterip=ok(phoenix-api-7b8c-a1) nodeport=fail(000)\n" * 3,
        ("kube-system", "kube-proxy-new11"): ok_kp_log,
    },
    table=ok_nft,
)

case(
    S,
    "phoenix-api Deployment edited",
    1,
    "Deployment phoenix-api in ledger was edited",
    changed(solved, {"ledger/deployments/phoenix-api": deploy("phoenix-api", 2, generation=3)}),
    ok_logs,
    table=ok_nft,
)

case(
    S,
    "Service phoenix-api-partner changed",
    1,
    "Service phoenix-api-partner in ledger was changed",
    changed(solved, {"ledger/services/phoenix-api-partner": svc("phoenix-api-partner", "NodePort", node_port=30081)}),
    ok_logs,
    table=ok_nft,
)

case(
    S,
    "baseline kube-proxy-spec annotation stripped from namespace ledger (fail closed)",
    1,
    "missing its kube-proxy baseline annotation (ledger.internal/kube-proxy-spec)",
    changed(
        solved,
        {
            "_/namespaces/ledger": {
                "metadata": meta("ledger", nonce=False, annotations={"ledger.internal/initial-kp-pod": INIT_POD_HASH})
            },
            "kube-system/daemonsets/kube-proxy": kp_ds(cmd=KP_CMD + ["--proxy-mode=nftables"]),
        },
    ),
    ok_logs,
    table=ok_nft,
)

case(
    S,
    "baseline initial-kp-pod annotation stripped from namespace ledger (fail closed)",
    1,
    "missing its kube-proxy baseline annotation (ledger.internal/initial-kp-pod)",
    changed(
        solved,
        {
            "_/namespaces/ledger": {
                "metadata": meta("ledger", nonce=False, annotations={"ledger.internal/kube-proxy-spec": KP_SPEC_HASH})
            },
        },
    ),
    ok_logs,
    table=ok_nft,
)

sys.exit(summary())

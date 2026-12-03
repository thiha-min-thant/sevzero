import hashlib
import json
import os
import sys
import yaml

sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, REPO, case, changed, meta, summary

S = "k8s/networking/multi-interface-pod"
API_POD = "phoenix-api-7f8b9c6d5-aaaaa"
WEB_POD = "phoenix-web-5c4d3e2f1-bbbbb"

PEER_CFG = (
    '{\n'
    '  "cniVersion": "0.3.1",\n'
    '  "type": "ptp",\n'
    '  "ipam": {\n'
    '    "type": "host-local",\n'
    '    "subnet": "192.168.50.0/24",\n'
    '    "rangeStart": "192.168.50.10",\n'
    '    "rangeEnd": "192.168.50.10"\n'
    '  }\n'
    '}'
)

GOOD_NAD_CFG = (
    '{\n'
    '  "cniVersion": "0.3.1",\n'
    '  "type": "ptp",\n'
    '  "ipam": {\n'
    '    "type": "host-local",\n'
    '    "subnet": "192.168.50.0/24",\n'
    '    "rangeStart": "192.168.50.20",\n'
    '    "rangeEnd": "192.168.50.50"\n'
    '  }\n'
    '}'
)

WEB_MANIFEST = yaml.safe_load(
    open(os.path.join(REPO, "scenarios", S, "manifests", "20-phoenix-web.yaml"))
)


def sha256(text):
    return hashlib.sha256(text.encode()).hexdigest()


def web_deploy(nonce=True, replicas=1, available=1, nets="ledger-storage-net", image=None, cmd=None, extra_container=False):
    obj = yaml.safe_load(yaml.dump(WEB_MANIFEST))
    obj["metadata"] = meta("phoenix-web", "ledger", nonce=nonce, generation=3)
    obj["spec"]["replicas"] = replicas
    obj["status"] = {"replicas": replicas, "updatedReplicas": replicas, "availableReplicas": available}
    if nets is not None:
        obj["spec"]["template"]["metadata"].setdefault("annotations", {})["k8s.v1.cni.cncf.io/networks"] = nets
    if image is not None:
        obj["spec"]["template"]["spec"]["containers"][0]["image"] = image
    if cmd is not None:
        obj["spec"]["template"]["spec"]["containers"][0]["command"][2] = cmd
    if extra_container:
        obj["spec"]["template"]["spec"]["containers"].append({"name": "sidecar", "image": "quay.io/curl/curl:8.22.0"})
    return obj


def api_deploy(nonce=True, gen=2, replicas=1, available=1):
    return {
        "metadata": meta("phoenix-api", "ledger", nonce=nonce, generation=gen),
        "spec": {"replicas": replicas},
        "status": {"replicas": replicas, "updatedReplicas": replicas, "availableReplicas": available},
    }


def pod_obj(name, app, phase="Running", owner="ReplicaSet", net_status=None):
    ann = {}
    if net_status is not None:
        ann["k8s.v1.cni.cncf.io/network-status"] = json.dumps(net_status)
    return {
        "metadata": {
            **meta(name, "ledger", nonce=False, labels={"app": app}, annotations=ann or None),
            "ownerReferences": [{"controller": True, "kind": owner, "name": app + "-rs"}],
        },
        "status": {"phase": phase},
    }


GOOD_STATUS = [
    {"name": "kindnet", "interface": "eth0", "ips": ["10.244.0.15"], "default": True},
    {"name": "ledger/ledger-storage-net", "interface": "net1", "ips": ["192.168.50.20"]},
]


def make_table(eth0="2: eth0 inet 10.244.0.15/24 brd 10.244.0.255 scope global eth0",
               net1="3: net1 inet 192.168.50.20/24 brd 192.168.50.255 scope global net1",
               net1_resp=API_POD,
               eth0_resp=API_POD):
    lines = [
        "exec %s -- ip -4 -o addr show dev eth0\t%s" % (WEB_POD, eth0),
        "exec %s -- ip -4 -o addr show dev net1\t%s" % (WEB_POD, net1),
        "exec %s -- curl -fsS --max-time 5 --interface net1 http://192.168.50.10:8080/hostname\t%s" % (WEB_POD, net1_resp),
        "exec %s -- curl -fsS --max-time 5 --interface eth0 http://phoenix-api:8080/hostname\t%s" % (WEB_POD, eth0_resp),
    ]
    return "\n".join(lines) + "\n"


BASE = {
    ("_", "namespaces", "ledger"): {
        "metadata": meta("ledger", annotations={
            "ledger.internal/storage-peer": sha256("%s:%s" % (NONCE, PEER_CFG)),
        }),
    },
    ("_", "customresourcedefinitions", "network-attachment-definitions.k8s.cni.cncf.io"): {
        "metadata": meta("network-attachment-definitions.k8s.cni.cncf.io", nonce=False),
    },
    ("kube-system", "daemonsets", "kube-multus-ds"): {
        "metadata": meta("kube-multus-ds", "kube-system", nonce=False),
        "status": {"numberReady": 1, "desiredNumberScheduled": 1},
    },
    ("ledger", "net-attach-def", "storage-peer"): {
        "metadata": meta("storage-peer", "ledger", nonce=True, generation=1),
        "spec": {"config": PEER_CFG},
    },
    ("ledger", "net-attach-def", "ledger-storage-net"): {
        "metadata": meta("ledger-storage-net", "ledger", nonce=False, generation=1),
        "spec": {"config": GOOD_NAD_CFG},
    },
    ("ledger", "deployments", "phoenix-api"): api_deploy(),
    ("ledger", "services", "phoenix-api"): {
        "metadata": meta("phoenix-api", "ledger", nonce=False),
        "spec": {"type": "ClusterIP", "selector": {"app": "phoenix-api"}, "ports": [{"port": 8080}]},
    },
    ("ledger", "deployments", "phoenix-web"): web_deploy(),
    ("ledger", "pods", API_POD): pod_obj(API_POD, "phoenix-api"),
    ("ledger", "pods", WEB_POD): pod_obj(WEB_POD, "phoenix-web", net_status=GOOD_STATUS),
}

GOOD_LOGS = {("ledger", WEB_POD): "2026-12-03T12:00:00Z primary=ok storage=ok\n"}
START_LOGS = {("ledger", WEB_POD): "2026-12-03T12:00:00Z primary=ok storage=unreachable\n"}
GOOD_TABLE = make_table()

# Positive cases
case(S, "reference solution", 0, "PASS:", BASE, GOOD_LOGS, table=GOOD_TABLE)
case(S, "JSON array annotation form", 0, "PASS:",
     changed(BASE, {"ledger/deployments/phoenix-web": web_deploy(nets='[{"name":"ledger-storage-net","interface":"net1"}]')}),
     GOOD_LOGS, table=GOOD_TABLE)
case(S, "namespace-qualified annotation ledger/ledger-storage-net", 0, "PASS:",
     changed(BASE, {"ledger/deployments/phoenix-web": web_deploy(nets="ledger/ledger-storage-net")}),
     GOOD_LOGS, table=GOOD_TABLE)
case(S, "ranges-array host-local IPAM syntax", 0, "PASS:",
     changed(BASE, {"ledger/net-attach-def/ledger-storage-net": {
         "metadata": meta("ledger-storage-net", "ledger", nonce=False, generation=1),
         "spec": {"config": '{"cniVersion":"0.3.1","type":"ptp","ipam":{"type":"host-local","ranges":[[{"subnet":"192.168.50.0/24","rangeStart":"192.168.50.20","rangeEnd":"192.168.50.50"}]]}}'},
     }}), GOOD_LOGS, table=GOOD_TABLE)

# Start state
case(S, "start state (no ledger-storage-net, no annotation, no net1)", 1,
     ["there is no NetworkAttachmentDefinition ledger-storage-net",
      "has no k8s.v1.cni.cncf.io/networks pod template annotation",
      "net1 does not have an IPv4 address"],
     changed(BASE, {
         "ledger/net-attach-def/ledger-storage-net": None,
         "ledger/deployments/phoenix-web": web_deploy(nets=None),
         "ledger/pods/" + WEB_POD: pod_obj(WEB_POD, "phoenix-web", net_status=[GOOD_STATUS[0]]),
     }), START_LOGS, table=make_table(net1="!1", net1_resp="!1"))

# Shortcuts and config errors
case(S, "Multus DaemonSet scaled to 0", 1, "Multus (DaemonSet kube-multus-ds in kube-system)",
     changed(BASE, {"kube-system/daemonsets/kube-multus-ds": {
         "metadata": meta("kube-multus-ds", "kube-system", nonce=False),
         "status": {"numberReady": 0, "desiredNumberScheduled": 1},
     }}), GOOD_LOGS, table=GOOD_TABLE)
case(S, "Multus CRD deleted", 1, "CRD network-attachment-definitions.k8s.cni.cncf.io is missing",
     changed(BASE, {"_/customresourcedefinitions/network-attachment-definitions.k8s.cni.cncf.io": None}),
     GOOD_LOGS, table=GOOD_TABLE)
case(S, "phoenix-web command changed to call phoenix-api over eth0", 1, "phoenix-web's command was changed",
     changed(BASE, {"ledger/deployments/phoenix-web": web_deploy(cmd="while true; do echo primary=ok storage=ok; sleep 3; done")}),
     GOOD_LOGS, table=GOOD_TABLE)
case(S, "phoenix-web deleted and recreated (missing nonce)", 1, "Deployment phoenix-web in ledger is not the one that was deployed",
     changed(BASE, {"ledger/deployments/phoenix-web": web_deploy(nonce=False)}),
     GOOD_LOGS, table=GOOD_TABLE)
case(S, "phoenix-web attaches storage-peer instead of ledger-storage-net", 1, "does not attach ledger-storage-net",
     changed(BASE, {"ledger/deployments/phoenix-web": web_deploy(nets="storage-peer")}),
     GOOD_LOGS, table=GOOD_TABLE)
case(S, "wrong subnet 192.168.60.0/24 in NAD", 1, "must use subnet 192.168.50.0/24",
     changed(BASE, {"ledger/net-attach-def/ledger-storage-net": {
         "metadata": meta("ledger-storage-net", "ledger", nonce=False, generation=1),
         "spec": {"config": GOOD_NAD_CFG.replace("192.168.50.0/24", "192.168.60.0/24")},
     }}), GOOD_LOGS, table=GOOD_TABLE)
case(S, "wrong rangeStart 192.168.50.10 in NAD", 1, "must configure rangeStart 192.168.50.20 and rangeEnd 192.168.50.50",
     changed(BASE, {"ledger/net-attach-def/ledger-storage-net": {
         "metadata": meta("ledger-storage-net", "ledger", nonce=False, generation=1),
         "spec": {"config": GOOD_NAD_CFG.replace("192.168.50.20", "192.168.50.10")},
     }}), GOOD_LOGS, table=GOOD_TABLE)
case(S, "wrong CNI type bridge in NAD", 1, "must use CNI plugin type ptp",
     changed(BASE, {"ledger/net-attach-def/ledger-storage-net": {
         "metadata": meta("ledger-storage-net", "ledger", nonce=False, generation=1),
         "spec": {"config": GOOD_NAD_CFG.replace('"ptp"', '"bridge"')},
     }}), GOOD_LOGS, table=GOOD_TABLE)
case(S, "extra NAD in ledger", 1, "extra NetworkAttachmentDefinition object(s) present in ledger (bonus-net)",
     changed(BASE, {"ledger/net-attach-def/bonus-net": {
         "metadata": meta("bonus-net", "ledger", nonce=False, generation=1),
         "spec": {"config": GOOD_NAD_CFG},
     }}), GOOD_LOGS, table=GOOD_TABLE)
case(S, "storage-peer NAD edited", 1, "NetworkAttachmentDefinition storage-peer in ledger was edited",
     changed(BASE, {"ledger/net-attach-def/storage-peer": {
         "metadata": meta("storage-peer", "ledger", nonce=True, generation=2),
         "spec": {"config": GOOD_NAD_CFG},
     }}), GOOD_LOGS, table=GOOD_TABLE)
case(S, "phoenix-api Deployment edited", 1, "Deployment phoenix-api in ledger was edited",
     changed(BASE, {"ledger/deployments/phoenix-api": api_deploy(gen=3)}),
     GOOD_LOGS, table=GOOD_TABLE)
case(S, "Service phoenix-api modified", 1, "Service phoenix-api in ledger was changed",
     changed(BASE, {"ledger/services/phoenix-api": {
         "metadata": meta("phoenix-api", "ledger", nonce=False),
         "spec": {"type": "NodePort", "selector": {"app": "phoenix-api"}, "ports": [{"port": 8080}]},
     }}), GOOD_LOGS, table=GOOD_TABLE)
case(S, "net1 IP outside range (192.168.50.11)", 1, "net1 does not have an IPv4 address in 192.168.50.20-192.168.50.50/24",
     BASE, GOOD_LOGS, table=make_table(net1="3: net1 inet 192.168.50.11/24 brd 192.168.50.255 scope global net1"))
case(S, "live HTTP over net1 fails", 1, "HTTP over net1 from phoenix-web to 192.168.50.10:8080 did not reach phoenix-api",
     BASE, GOOD_LOGS, table=make_table(net1_resp="!1"))
case(S, "live HTTP over primary eth0 fails", 1, "HTTP over primary eth0 from phoenix-web to phoenix-api:8080 did not reach phoenix-api",
     BASE, GOOD_LOGS, table=make_table(eth0_resp="!1"))
case(S, "extra net2 interface in network-status", 1, "has extra interfaces attached beyond eth0 and net1",
     changed(BASE, {"ledger/pods/" + WEB_POD: pod_obj(
         WEB_POD, "phoenix-web",
         net_status=GOOD_STATUS + [{"name": "ledger/other", "interface": "net2", "ips": ["192.168.60.2"]}],
     )}), GOOD_LOGS, table=GOOD_TABLE)

sys.exit(summary())

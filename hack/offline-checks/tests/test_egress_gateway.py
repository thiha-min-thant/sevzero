import hashlib
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/networking/egress-gateway"
CP = "sev-test-control-plane"
W1 = "sev-test-worker"
W2 = "sev-test-worker2"
W1_IP = "172.18.0.3"
W2_IP = "172.18.0.4"


def h(name):
    return hashlib.sha256(("%s:%s" % (NONCE, name)).encode()).hexdigest()


def node(name, ip, labels=None):
    return {
        "metadata": meta(name, nonce=False, labels=labels or {}),
        "status": {"addresses": [{"type": "InternalIP", "address": ip}]},
    }


def deploy(name, ns="ledger", generation=2, replicas=1, avail=1, nonce=True):
    return {
        "metadata": meta(name, ns, nonce=nonce, generation=generation),
        "spec": {"replicas": replicas},
        "status": {"availableReplicas": avail},
    }


def pod(name, ns, app, node_name):
    return {
        "metadata": meta(name, ns, nonce=False, labels={"app": app}),
        "spec": {"nodeName": node_name},
    }


def cegp(name="reporter-egress", cidrs=None, gw_sel=None):
    return {
        "metadata": meta(name, nonce=False),
        "spec": {
            "selectors": [{
                "namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "ledger"}},
                "podSelector": {"matchLabels": {"app": "phoenix-reporter"}},
            }],
            "destinationCIDRs": cidrs if cidrs is not None else ["198.51.100.50/32"],
            "egressGateway": {
                "nodeSelector": gw_sel if gw_sel is not None else {"matchLabels": {"role": "egress-gateway"}},
                "interface": "eth0",
            },
        },
    }


solved = {
    ("_", "namespaces", "ledger"): {
        "metadata": meta("ledger", annotations={
            "ledger.internal/workload-node": h(W1),
            "ledger.internal/gateway-node": h(W2),
        }),
    },
    ("_", "nodes", CP): node(CP, "172.18.0.2", {"node-role.kubernetes.io/control-plane": ""}),
    ("_", "nodes", W1): node(W1, W1_IP, {"role": "workload"}),
    ("_", "nodes", W2): node(W2, W2_IP, {"role": "egress-gateway"}),
    ("ledger", "deployments", "phoenix-reporter"): deploy("phoenix-reporter", "ledger"),
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web", "ledger"),
    ("gameday", "deployments", "phoenix-reporter"): deploy("phoenix-reporter", "gameday"),
    ("gameday", "deployments", "wren-sink"): deploy("wren-sink", "gameday"),
    ("ledger", "pods", "phoenix-reporter-a"): pod("phoenix-reporter-a", "ledger", "phoenix-reporter", W1),
    ("ledger", "pods", "phoenix-web-a"): pod("phoenix-web-a", "ledger", "phoenix-web", W1),
    ("gameday", "pods", "phoenix-reporter-a"): pod("phoenix-reporter-a", "gameday", "phoenix-reporter", W1),
    ("kube-system", "daemonsets", "cilium"): {"metadata": meta("cilium", "kube-system", nonce=False),
                                              "status": {"numberReady": 3}},
    ("kube-system", "deployments", "cilium-operator"): deploy("cilium-operator", "kube-system", nonce=False),
    ("kube-system", "configmaps", "cilium-config"): {
        "metadata": meta("cilium-config", "kube-system", nonce=False),
        "data": {
            "enable-egress-gateway": "true",
            "enable-bpf-masquerade": "true",
            "kube-proxy-replacement": "true",
        },
    },
    ("_", "ciliumegressgatewaypolicies", "reporter-egress"): cegp(),
}

ok_logs = {
    ("ledger", "deploy/phoenix-reporter"):
        "2026-12-03T14:00:00Z partner=%s other=%s\n2026-12-03T14:00:03Z partner=%s other=%s\n" % (W2_IP, W1_IP, W2_IP, W1_IP),
    ("ledger", "deploy/phoenix-web"):
        "2026-12-03T14:00:00Z partner=%s\n2026-12-03T14:00:03Z partner=%s\n" % (W1_IP, W1_IP),
    ("gameday", "deploy/phoenix-reporter"):
        "2026-12-03T14:00:00Z partner=%s\n2026-12-03T14:00:03Z partner=%s\n" % (W1_IP, W1_IP),
}

case(S, "the reference solution", 0, "PASS: ledger/phoenix-reporter exits to 198.51.100.50 via", solved, ok_logs)

start_logs = dict(ok_logs)
start_logs[("ledger", "deploy/phoenix-reporter")] = (
    "2026-12-03T14:00:00Z partner=%s other=%s\n2026-12-03T14:00:03Z partner=%s other=%s\n" % (W1_IP, W1_IP, W1_IP, W1_IP)
)
case(S, "the start state (no policy)", 1, "there is no CiliumEgressGatewayPolicy named reporter-egress",
     changed(solved, {"_/ciliumegressgatewaypolicies/reporter-egress": None}), start_logs)

case(S, "destinationCIDRs 0.0.0.0/0", 1, 'must target destinationCIDRs ["198.51.100.50/32"] only',
     changed(solved, {"_/ciliumegressgatewaypolicies/reporter-egress": cegp(cidrs=["0.0.0.0/0"])}), ok_logs)

case(S, "destinationCIDRs 198.51.100.0/24", 1, 'must target destinationCIDRs ["198.51.100.50/32"] only',
     changed(solved, {"_/ciliumegressgatewaypolicies/reporter-egress": cegp(cidrs=["198.51.100.0/24"])}), ok_logs)

case(S, "second CiliumEgressGatewayPolicy added beside reporter-egress", 1,
     "expected only CiliumEgressGatewayPolicy reporter-egress",
     changed(solved, {"_/ciliumegressgatewaypolicies/extra-egress": cegp("extra-egress")}), ok_logs)

case(S, "policy fails to redirect partner traffic", 1,
     "phoenix-reporter in ledger must reach 198.51.100.50 from",
     solved, start_logs)

both_gw_logs = dict(ok_logs)
both_gw_logs[("ledger", "deploy/phoenix-reporter")] = (
    "2026-12-03T14:00:00Z partner=%s other=%s\n2026-12-03T14:00:03Z partner=%s other=%s\n" % (W2_IP, W2_IP, W2_IP, W2_IP)
)
case(S, "198.51.100.60 also exits via gateway", 1,
     "sending 198.51.100.60 through the egress gateway too",
     solved, both_gw_logs)

web_leak_logs = dict(ok_logs)
web_leak_logs[("ledger", "deploy/phoenix-web")] = (
    "2026-12-03T14:00:00Z partner=%s\n2026-12-03T14:00:03Z partner=%s\n" % (W2_IP, W2_IP)
)
case(S, "overly broad podSelector redirects phoenix-web too", 1,
     "phoenix-web in ledger must keep exiting from",
     solved, web_leak_logs)

gd_leak_logs = dict(ok_logs)
gd_leak_logs[("gameday", "deploy/phoenix-reporter")] = (
    "2026-12-03T14:00:00Z partner=%s\n2026-12-03T14:00:03Z partner=%s\n" % (W2_IP, W2_IP)
)
case(S, "missing namespaceSelector redirects gameday/phoenix-reporter too", 1,
     "phoenix-reporter in gameday must keep exiting from",
     solved, gd_leak_logs)

case(S, "phoenix-reporter pod moved onto worker2", 1,
     "pod app=phoenix-reporter in ledger must stay running on",
     changed(solved, {"ledger/pods/phoenix-reporter-a": pod("phoenix-reporter-a", "ledger", "phoenix-reporter", W2)}),
     ok_logs)

case(S, "phoenix-reporter Deployment edited", 1,
     "Deployment phoenix-reporter in ledger was edited",
     changed(solved, {"ledger/deployments/phoenix-reporter": deploy("phoenix-reporter", "ledger", generation=3)}),
     ok_logs)

case(S, "role=egress-gateway label moved to worker1", 1,
     "node label role=egress-gateway must stay on",
     changed(solved, {
         "_/nodes/" + W1: node(W1, W1_IP, {"role": "egress-gateway"}),
         "_/nodes/" + W2: node(W2, W2_IP, {}),
     }), ok_logs)

case(S, "Cilium agent not ready on all nodes", 1,
     "Cilium (ds/cilium ready=2/3",
     changed(solved, {"kube-system/daemonsets/cilium": {"metadata": meta("cilium", "kube-system", nonce=False),
                                                        "status": {"numberReady": 2}}}), ok_logs)

case(S, "cilium-config altered", 1,
     "cilium-config was changed",
     changed(solved, {"kube-system/configmaps/cilium-config": {
         "metadata": meta("cilium-config", "kube-system", nonce=False),
         "data": {"enable-egress-gateway": "false", "enable-bpf-masquerade": "true", "kube-proxy-replacement": "true"},
     }}), ok_logs)

case(S, "namespace ledger recreated without nonce", 1,
     "namespace ledger or the worker nodes are not the ones that were deployed",
     changed(solved, {"_/namespaces/ledger": {"metadata": meta("ledger", nonce=False)}}), ok_logs)

sys.exit(summary())

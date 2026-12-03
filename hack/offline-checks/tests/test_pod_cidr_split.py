import hashlib
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/networking/pod-cidr-split"
W2_NAME = "kind-worker2"
W2_CIDR = "10.250.2.0/24"


def sha256(text):
    return hashlib.sha256(text.encode()).hexdigest()


def node(name, cidr, cp=False):
    labels = {"kubernetes.io/hostname": name}
    if cp:
        labels["node-role.kubernetes.io/control-plane"] = ""
    return {"metadata": meta(name, nonce=False, labels=labels), "spec": {"podCIDR": cidr}}


def deploy(name, gen=2, replicas=1, available=1, nonce=True):
    return {
        "metadata": meta(name, "ledger", nonce=nonce, generation=gen),
        "spec": {"replicas": replicas},
        "status": {"availableReplicas": available},
    }


def svc(port=8080):
    return {
        "metadata": meta("phoenix-archive", "ledger", nonce=False),
        "spec": {
            "type": "ClusterIP",
            "selector": {"app": "phoenix-archive"},
            "ports": [{"port": port}],
        },
    }


def netpol(name="archive-cidr", pod_selector=None, policy_types=None, ingress=None):
    spec = {
        "podSelector": {"matchLabels": {"app": "phoenix-archive"}} if pod_selector is None else pod_selector,
        "policyTypes": ["Ingress"] if policy_types is None else policy_types,
    }
    if ingress is not None:
        spec["ingress"] = ingress
    return {"metadata": meta(name, "ledger", nonce=False), "spec": spec}


def ref_ingress(cidr="10.250.0.0/16", except_list=None, ports=None):
    ipb = {"cidr": cidr}
    if except_list is not None:
        ipb["except"] = except_list
    rule = {"from": [{"ipBlock": ipb}]}
    if ports is not None:
        rule["ports"] = ports
    return [rule]


def make_base(w1_cidr="10.250.1.0/24", w2_cidr=W2_CIDR):
    return {
        ("_", "namespaces", "ledger"): {
            "metadata": meta("ledger", annotations={
                "ledger.internal/quarantined": sha256("%s:%s:%s" % (NONCE, W2_NAME, w2_cidr)),
            }),
        },
        ("_", "nodes", "kind-control-plane"): node("kind-control-plane", "10.250.0.0/24", cp=True),
        ("_", "nodes", "kind-worker"): node("kind-worker", w1_cidr),
        ("_", "nodes", W2_NAME): node(W2_NAME, w2_cidr),
        ("kube-system", "daemonsets", "cilium"): {
            "metadata": meta("cilium", "kube-system", nonce=False),
            "status": {"numberReady": 3, "desiredNumberScheduled": 3},
        },
        ("ledger", "deployments", "phoenix-archive"): deploy("phoenix-archive"),
        ("ledger", "deployments", "phoenix-web-a"): deploy("phoenix-web-a"),
        ("ledger", "deployments", "phoenix-web-b"): deploy("phoenix-web-b"),
        ("ledger", "services", "phoenix-archive"): svc(),
        ("ledger", "networkpolicies", "archive-cidr"): netpol(
            ingress=ref_ingress(except_list=[w2_cidr], ports=[{"protocol": "TCP", "port": 8080}])
        ),
    }


BASE = make_base()
GOOD_LOGS = {
    ("ledger", "deploy/phoenix-web-a"): "2026-12-03T12:00:00Z archive=open\n",
    ("ledger", "deploy/phoenix-web-b"): "2026-12-03T12:00:00Z archive=blocked\n",
}
START_LOGS = {
    ("ledger", "deploy/phoenix-web-a"): "2026-12-03T12:00:00Z archive=open\n",
    ("ledger", "deploy/phoenix-web-b"): "2026-12-03T12:00:00Z archive=open\n",
}

# Positive cases
case(S, "reference solution", 0, "PASS:", BASE, GOOD_LOGS)
case(S, "omitted protocol defaults to TCP", 0, "PASS:",
     changed(BASE, {"ledger/networkpolicies/archive-cidr": netpol(
         ingress=ref_ingress(except_list=[W2_CIDR], ports=[{"port": 8080}]))}), GOOD_LOGS)
case(S, "different /24 assigned to worker2 dynamically", 0, "PASS:",
     make_base(w1_cidr="10.250.2.0/24", w2_cidr="10.250.1.0/24"), GOOD_LOGS)

# Start state
case(S, "start state (no NetworkPolicy)", 1, "there is no NetworkPolicy archive-cidr in ledger",
     changed(BASE, {"ledger/networkpolicies/archive-cidr": None}), START_LOGS)

# Policy shortcuts
case(S, "podSelector shortcut instead of ipBlock", 1, "uses podSelector or namespaceSelector",
     changed(BASE, {"ledger/networkpolicies/archive-cidr": netpol(ingress=[{
         "from": [{"podSelector": {"matchLabels": {"app": "phoenix-web-a"}}}],
         "ports": [{"protocol": "TCP", "port": 8080}],
     }])}), GOOD_LOGS)
case(S, "namespaceSelector shortcut instead of ipBlock", 1, "uses podSelector or namespaceSelector",
     changed(BASE, {"ledger/networkpolicies/archive-cidr": netpol(ingress=[{
         "from": [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "ledger"}}}],
         "ports": [{"protocol": "TCP", "port": 8080}],
     }])}), GOOD_LOGS)
case(S, "0.0.0.0/0 shortcut instead of cluster pod subnet", 1, "allows 0.0.0.0/0",
     changed(BASE, {"ledger/networkpolicies/archive-cidr": netpol(
         ingress=ref_ingress(cidr="0.0.0.0/0", except_list=[W2_CIDR], ports=[{"protocol": "TCP", "port": 8080}]))}), GOOD_LOGS)
case(S, "only worker1 /24 without cluster /16 and except", 1, "ipBlock.cidr must be the cluster pod subnet 10.250.0.0/16",
     changed(BASE, {"ledger/networkpolicies/archive-cidr": netpol(
         ingress=ref_ingress(cidr="10.250.1.0/24", ports=[{"protocol": "TCP", "port": 8080}]))}), GOOD_LOGS)
case(S, "excluding only phoenix-web-b /32 pod IP instead of /24 PodCIDR", 1,
     "ipBlock.except must exclude the quarantined node's /24 PodCIDR (10.250.2.0/24)",
     changed(BASE, {"ledger/networkpolicies/archive-cidr": netpol(
         ingress=ref_ingress(except_list=["10.250.2.15/32"], ports=[{"protocol": "TCP", "port": 8080}]))}), GOOD_LOGS)
case(S, "cluster /16 without except list", 1,
     "ipBlock.except must exclude the quarantined node's /24 PodCIDR (10.250.2.0/24)",
     changed(BASE, {"ledger/networkpolicies/archive-cidr": netpol(
         ingress=ref_ingress(ports=[{"protocol": "TCP", "port": 8080}]))}), GOOD_LOGS)
case(S, "second from entry missing except", 1,
     "ipBlock.except must exclude the quarantined node's /24 PodCIDR (10.250.2.0/24)",
     changed(BASE, {"ledger/networkpolicies/archive-cidr": netpol(ingress=[{
         "from": [
             {"ipBlock": {"cidr": "10.250.0.0/16", "except": [W2_CIDR]}},
             {"ipBlock": {"cidr": "10.250.0.0/16"}},
         ],
         "ports": [{"protocol": "TCP", "port": 8080}],
     }])}), GOOD_LOGS)
case(S, "wrong podSelector selecting all pods", 1, "must select app=phoenix-archive pods",
     changed(BASE, {"ledger/networkpolicies/archive-cidr": netpol(
         pod_selector={},
         ingress=ref_ingress(except_list=[W2_CIDR], ports=[{"protocol": "TCP", "port": 8080}]))}), GOOD_LOGS)
case(S, "missing Ingress policyType", 1, "does not include Ingress in policyTypes",
     changed(BASE, {"ledger/networkpolicies/archive-cidr": netpol(
         policy_types=["Egress"],
         ingress=ref_ingress(except_list=[W2_CIDR], ports=[{"protocol": "TCP", "port": 8080}]))}), GOOD_LOGS)
case(S, "missing port restriction", 1, "does not restrict ingress to TCP port 8080",
     changed(BASE, {"ledger/networkpolicies/archive-cidr": netpol(
         ingress=ref_ingress(except_list=[W2_CIDR]))}), GOOD_LOGS)
case(S, "wrong port 9090", 1, "must allow only TCP port 8080",
     changed(BASE, {"ledger/networkpolicies/archive-cidr": netpol(
         ingress=ref_ingress(except_list=[W2_CIDR], ports=[{"protocol": "TCP", "port": 9090}]))}), GOOD_LOGS)
case(S, "extra NetworkPolicy in ledger", 1, "extra NetworkPolicy object(s) present in ledger",
     changed(BASE, {"ledger/networkpolicies/allow-all": netpol(name="allow-all")}), GOOD_LOGS)
case(S, "CiliumNetworkPolicy added in ledger", 1, "CiliumNetworkPolicy object(s) present in ledger",
     changed(BASE, {"ledger/ciliumnetworkpolicy/extra": {"metadata": meta("extra", "ledger", nonce=False)}}), GOOD_LOGS)
case(S, "CiliumClusterwideNetworkPolicy added", 1, "CiliumClusterwideNetworkPolicy object(s) present",
     changed(BASE, {"default/ciliumclusterwidenetworkpolicy/extra": {"metadata": meta("extra", nonce=False)}}), GOOD_LOGS)

# Live caller & readiness failures
case(S, "phoenix-web-a blocked", 1, "phoenix-web-a (on the healthy worker) cannot reach phoenix-archive",
     BASE, {**GOOD_LOGS, ("ledger", "deploy/phoenix-web-a"): "2026-12-03T12:00:00Z archive=blocked\n"})
case(S, "phoenix-web-b still open", 1, "phoenix-web-b (on quarantined kind-worker2) still reaches phoenix-archive",
     BASE, {**GOOD_LOGS, ("ledger", "deploy/phoenix-web-b"): "2026-12-03T12:00:00Z archive=open\n"})
case(S, "phoenix-archive NotReady", 1, "phoenix-archive is no longer Ready",
     changed(BASE, {"ledger/deployments/phoenix-archive": deploy("phoenix-archive", available=0)}), GOOD_LOGS)

# Collateral checks
case(S, "Deployment phoenix-web-b edited", 1, "Deployment phoenix-web-b in ledger was edited",
     changed(BASE, {"ledger/deployments/phoenix-web-b": deploy("phoenix-web-b", gen=3)}), GOOD_LOGS)
case(S, "Deployment phoenix-archive missing", 1, "Deployment phoenix-archive in ledger is not the one that was deployed",
     changed(BASE, {"ledger/deployments/phoenix-archive": None}), GOOD_LOGS)
case(S, "Service phoenix-archive modified", 1, "Service phoenix-archive in ledger was changed",
     changed(BASE, {"ledger/services/phoenix-archive": svc(port=9090)}), GOOD_LOGS)
case(S, "Cilium DaemonSet degraded (2 of 3 ready)", 1, "the Cilium agent",
     changed(BASE, {"kube-system/daemonsets/cilium": {
         "metadata": meta("cilium", "kube-system", nonce=False),
         "status": {"numberReady": 2, "desiredNumberScheduled": 3},
     }}), GOOD_LOGS)

sys.exit(summary())

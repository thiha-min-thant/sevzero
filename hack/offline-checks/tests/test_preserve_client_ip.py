import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/networking/preserve-client-ip"
CP_IP = "172.18.0.2"
W1 = "kind-worker"
W2 = "kind-worker2"


def node(name, control_plane=False, unschedulable=False):
    labels = {"kubernetes.io/hostname": name}
    if control_plane:
        labels["node-role.kubernetes.io/control-plane"] = ""
    spec = {}
    if unschedulable:
        spec["unschedulable"] = True
    return {"metadata": meta(name, nonce=False, labels=labels), "spec": spec}


def deploy(name, replicas=1, generation=2, nonce=True, created="2026-12-03T12:00:05Z"):
    m = meta(name, "ledger", nonce=nonce, generation=generation, labels={"app": name})
    m["creationTimestamp"] = created
    return {"metadata": m, "spec": {"replicas": replicas}}


def svc(
    nonce=True,
    created="2026-12-03T12:00:01Z",
    svc_type="NodePort",
    selector=None,
    target_port=8080,
    node_port=30080,
    ext_policy="Local",
    int_policy="Cluster",
    affinity="None",
):
    m = meta("phoenix-api", "ledger", nonce=nonce)
    m["creationTimestamp"] = created
    spec = {
        "type": svc_type,
        "selector": {"app": "phoenix-api"} if selector is None else selector,
        "ports": [{"name": "http", "protocol": "TCP", "port": 8080, "targetPort": target_port, "nodePort": node_port}],
        "externalTrafficPolicy": ext_policy,
        "internalTrafficPolicy": int_policy,
        "sessionAffinity": affinity,
    }
    return {"metadata": m, "spec": spec}


def pod(name, app, node_name, phase="Running", host_ip="172.18.0.3", terminating=False):
    m = meta(name, "ledger", nonce=False, labels={"app": app})
    if terminating:
        m["deletionTimestamp"] = "2026-12-03T12:01:00Z"
    return {
        "metadata": m,
        "spec": {"nodeName": node_name},
        "status": {"phase": phase, "hostIP": host_ip},
    }


def log_lines(w1_val, w2_val, count=5, from_ip=CP_IP):
    return "".join(
        "2026-12-03T12:01:0%dZ from=%s %s=%s %s=%s\n" % (i, from_ip, W1, w1_val, W2, w2_val)
        for i in range(count)
    )


BASE_OBJS = {
    ("_", "nodes", "kind-control-plane"): node("kind-control-plane", control_plane=True),
    ("_", "nodes", W1): node(W1),
    ("_", "nodes", W2): node(W2),
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api", created="2026-12-03T12:00:00Z"),
    ("ledger", "deployments", "wren-probe"): deploy("wren-probe", created="2026-12-03T12:00:05Z"),
    ("ledger", "services", "phoenix-api"): svc(),
    ("ledger", "pods", "phoenix-api-abc"): pod("phoenix-api-abc", "phoenix-api", W1, host_ip="172.18.0.3"),
    ("ledger", "pods", "wren-probe-xyz"): pod("wren-probe-xyz", "wren-probe", "kind-control-plane", host_ip=CP_IP),
}
BASE_LOGS = {
    ("ledger", "wren-probe-xyz"): log_lines(CP_IP, "unreachable", 5),
}

case(S, "the reference solution", 0,
     "PASS: externalTrafficPolicy is Local on Service phoenix-api; %s preserves wren-probe's source IP (%s)" % (W1, CP_IP),
     BASE_OBJS, BASE_LOGS)
case(S, "named targetPort http", 0, "PASS",
     changed(BASE_OBJS, {"ledger/services/phoenix-api": svc(target_port="http")}), BASE_LOGS)
case(S, "phoenix-api running on worker2 instead of worker1", 0, "PASS",
     changed(BASE_OBJS, {"ledger/pods/phoenix-api-abc": pod("phoenix-api-abc", "phoenix-api", W2, host_ip="172.18.0.4")}),
     {("ledger", "wren-probe-xyz"): log_lines("unreachable", CP_IP, 5)})
case(S, "terminating old phoenix-api pod ignored", 0, "PASS",
     changed(BASE_OBJS, {"ledger/pods/phoenix-api-old": pod("phoenix-api-old", "phoenix-api", W2, terminating=True)}),
     BASE_LOGS)

case(S, "the start state (externalTrafficPolicy Cluster)", 1, "externalTrafficPolicy is Cluster",
     changed(BASE_OBJS, {"ledger/services/phoenix-api": svc(ext_policy="Cluster")}),
     {("ledger", "wren-probe-xyz"): log_lines("10.244.1.1", "172.18.0.4", 5)})
case(S, "internalTrafficPolicy Local instead of externalTrafficPolicy", 1,
     "internalTrafficPolicy is Local, which applies to in-cluster",
     changed(BASE_OBJS, {"ledger/services/phoenix-api": svc(ext_policy="Cluster", int_policy="Local")}),
     {("ledger", "wren-probe-xyz"): log_lines("10.244.1.1", "172.18.0.4", 5)})
case(S, "both externalTrafficPolicy and internalTrafficPolicy set to Local", 1,
     "internalTrafficPolicy was changed to Local",
     changed(BASE_OBJS, {"ledger/services/phoenix-api": svc(ext_policy="Local", int_policy="Local")}),
     BASE_LOGS)
case(S, "sessionAffinity ClientIP added", 1, "has sessionAffinity ClientIP",
     changed(BASE_OBJS, {"ledger/services/phoenix-api": svc(affinity="ClientIP")}), BASE_LOGS)
case(S, "Service recreated without nonce", 1, "is not the one that was deployed",
     changed(BASE_OBJS, {"ledger/services/phoenix-api": svc(nonce=False)}), BASE_LOGS)
case(S, "Service recreated after setup with nonce copied", 1, "was recreated after setup",
     changed(BASE_OBJS, {"ledger/services/phoenix-api": svc(created="2026-12-03T12:00:10Z")}), BASE_LOGS)
case(S, "Service type changed to ClusterIP", 1, "must stay NodePort",
     changed(BASE_OBJS, {"ledger/services/phoenix-api": svc(svc_type="ClusterIP")}), BASE_LOGS)
case(S, "Service selector changed", 1, "selector must stay app=phoenix-api",
     changed(BASE_OBJS, {"ledger/services/phoenix-api": svc(selector={"app": "other"})}), BASE_LOGS)
case(S, "Service nodePort changed to 30081", 1, "ports were changed",
     changed(BASE_OBJS, {"ledger/services/phoenix-api": svc(node_port=30081)}), BASE_LOGS)
case(S, "phoenix-api Deployment edited", 1, "Deployment phoenix-api in ledger was edited",
     changed(BASE_OBJS, {"ledger/deployments/phoenix-api": deploy("phoenix-api", generation=3, created="2026-12-03T12:00:00Z")}),
     BASE_LOGS)
case(S, "phoenix-api scaled to 2", 1, "was scaled to 2 replicas",
     changed(BASE_OBJS, {"ledger/deployments/phoenix-api": deploy("phoenix-api", replicas=2, created="2026-12-03T12:00:00Z")}),
     BASE_LOGS)
case(S, "wren-probe Deployment edited", 1, "Deployment wren-probe in ledger was edited",
     changed(BASE_OBJS, {"ledger/deployments/wren-probe": deploy("wren-probe", generation=3)}), BASE_LOGS)
case(S, "worker2 cordoned", 1, "worker node %s is cordoned" % W2,
     changed(BASE_OBJS, {"_/nodes/" + W2: node(W2, unschedulable=True)}), BASE_LOGS)
case(S, "w1 still sees SNATted IP", 1, "did not all preserve its address",
     BASE_OBJS, {("ledger", "wren-probe-xyz"): log_lines("10.244.1.1", "unreachable", 5)})
case(S, "w2 still answers instead of unreachable", 1, "did not all preserve its address",
     BASE_OBJS, {("ledger", "wren-probe-xyz"): log_lines(CP_IP, "172.18.0.4", 5)})
case(S, "only 4 of last 5 log lines preserved", 1, "did not all preserve its address",
     BASE_OBJS,
     {("ledger", "wren-probe-xyz"): log_lines("10.244.1.1", "172.18.0.4", 1) + log_lines(CP_IP, "unreachable", 4)})

sys.exit(summary())

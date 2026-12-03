import hashlib
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/networking/expose-with-ip-pool"
CP = "sev-test-control-plane"
E1 = "sev-test-worker"
E2 = "sev-test-worker2"
VIP = "198.51.100.240"


def h(name):
    return hashlib.sha256(("%s:%s" % (NONCE, name)).encode()).hexdigest()


def node(name, labels=None):
    return {"metadata": meta(name, nonce=False, labels=labels or {})}


def deploy(name, ns="ledger", generation=2, replicas=1, avail=1, nonce=True):
    return {
        "metadata": meta(name, ns, nonce=nonce, generation=generation),
        "spec": {"replicas": replicas},
        "status": {"availableReplicas": avail},
    }


def svc(name, typ="ClusterIP", port=8080, target=8080, proto="TCP", labels=None, nonce=True,
        selector=None, ext_ips=None, lb_ip=None):
    obj = {
        "metadata": meta(name, "ledger", nonce=nonce, labels=labels),
        "spec": {
            "type": typ,
            "selector": selector if selector is not None else {"app": "phoenix-api"},
            "ports": [{"name": "http", "port": port, "targetPort": target, "protocol": proto}],
        },
    }
    if ext_ips:
        obj["spec"]["externalIPs"] = ext_ips
    if lb_ip:
        obj["status"] = {"loadBalancer": {"ingress": [{"ip": lb_ip}]}}
    return obj


def pool(name="ledger-pool", blocks=None, selector=None, disabled=False, conflict="False"):
    spec = {
        "blocks": blocks if blocks is not None else [{"cidr": "198.51.100.240/28"}],
        "disabled": disabled,
    }
    if selector is not None:
        spec["serviceSelector"] = selector
    return {
        "metadata": meta(name, nonce=False),
        "spec": spec,
        "status": {"conditions": [{"type": "cilium.io/PoolConflict", "status": conflict}]},
    }


def l2(name="ledger-l2", lb=True, ifaces=None, node_sel=None, svc_sel=None):
    spec = {"loadBalancerIPs": lb}
    if ifaces is not None:
        spec["interfaces"] = ifaces
    if node_sel is not None:
        spec["nodeSelector"] = node_sel
    if svc_sel is not None:
        spec["serviceSelector"] = svc_sel
    return {"metadata": meta(name, nonce=False), "spec": spec}


def lease(name, holder=""):
    return {"metadata": meta(name, "kube-system", nonce=False), "spec": {"holderIdentity": holder}}


def cilium_pod(name, node_name):
    return {"metadata": meta(name, "kube-system", nonce=False, labels={"k8s-app": "cilium"}),
            "spec": {"nodeName": node_name}}


solved = {
    ("_", "namespaces", "ledger"): {
        "metadata": meta("ledger", annotations={
            "ledger.internal/cp-node": h(CP),
            "ledger.internal/edge-1": h(E1),
            "ledger.internal/edge-2": h(E2),
        }),
    },
    ("_", "nodes", CP): node(CP, {"node-role.kubernetes.io/control-plane": ""}),
    ("_", "nodes", E1): node(E1, {"role": "edge"}),
    ("_", "nodes", E2): node(E2, {"role": "edge"}),
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api", replicas=2, avail=2),
    ("ledger", "deployments", "wren-probe"): deploy("wren-probe", replicas=1, avail=1),
    ("ledger", "services", "phoenix-api"): svc("phoenix-api", "ClusterIP", 8080, 8080),
    ("ledger", "services", "phoenix-internal"): svc("phoenix-internal", "LoadBalancer", 8080, 8080),
    ("ledger", "services", "phoenix-edge"): svc("phoenix-edge", "LoadBalancer", 80, 8080,
                                                labels={"expose": "external"}, nonce=False, lb_ip=VIP),
    ("kube-system", "daemonsets", "cilium"): {"metadata": meta("cilium", "kube-system", nonce=False),
                                              "status": {"numberReady": 3}},
    ("kube-system", "deployments", "cilium-operator"): deploy("cilium-operator", "kube-system", nonce=False),
    ("kube-system", "configmaps", "cilium-config"): {
        "metadata": meta("cilium-config", "kube-system", nonce=False),
        "data": {
            "enable-l2-announcements": "true",
            "kube-proxy-replacement": "true",
            "enable-lb-ipam": "true",
        },
    },
    ("kube-system", "pods", "cilium-cp"): cilium_pod("cilium-cp", CP),
    ("kube-system", "pods", "cilium-e1"): cilium_pod("cilium-e1", E1),
    ("kube-system", "pods", "cilium-e2"): cilium_pod("cilium-e2", E2),
    ("kube-system", "leases", "cilium-l2announce-ledger.phoenix-edge"): lease("cilium-l2announce-ledger.phoenix-edge", E2),
    ("_", "ciliumloadbalancerippools", "ledger-pool"): pool(selector={"matchLabels": {"expose": "external"}}),
    ("_", "ciliuml2announcementpolicies", "ledger-l2"): l2(
        ifaces=["^eth0$"],
        node_sel={"matchLabels": {"role": "edge"}},
        svc_sel={"matchLabels": {"expose": "external"}},
    ),
}

OK_TABLE = (
    "*exec cilium-e2 *db/show l2-announce*\tIP               NetworkInterface\\n%s   eth0\\n\n"
    "*exec cilium-e1 *db/show l2-announce*\tIP               NetworkInterface\\n\n"
    "*exec cilium-cp *db/show l2-announce*\tIP               NetworkInterface\\n\n"
    "*exec deploy/wren-probe *http://%s/hostname*\tphoenix-api-7f8b-abcde\n"
) % (VIP, VIP)

case(S, "the reference solution", 0, "PASS: phoenix-edge is assigned %s from 198.51.100.240/28" % VIP,
     solved, {}, table=OK_TABLE)

case(S, "start/stop block inside 198.51.100.240/28 and targetPort http", 0, "PASS:",
     changed(solved, {
         "ledger/services/phoenix-edge": svc("phoenix-edge", "LoadBalancer", 80, "http",
                                             labels={"expose": "external"}, nonce=False, lb_ip=VIP),
         "_/ciliumloadbalancerippools/ledger-pool": pool(
             blocks=[{"start": "198.51.100.241", "stop": "198.51.100.250"}],
             selector={"matchLabels": {"expose": "external"}},
         ),
     }), {}, table=OK_TABLE)

case(S, "matchExpressions selectors on pool and L2 policy", 0, "PASS:",
     changed(solved, {
         "_/ciliumloadbalancerippools/ledger-pool": pool(
             selector={"matchExpressions": [{"key": "expose", "operator": "In", "values": ["external"]}]},
         ),
         "_/ciliuml2announcementpolicies/ledger-l2": l2(
             ifaces=["eth0"],
             node_sel={"matchExpressions": [{"key": "role", "operator": "In", "values": ["edge"]}]},
             svc_sel={"matchExpressions": [{"key": "expose", "operator": "In", "values": ["external"]}]},
         ),
     }), {}, table=OK_TABLE)

case(S, "the start state (none of the three objects exist)", 1,
     ["there is no Service named phoenix-edge",
      "there is no CiliumLoadBalancerIPPool named ledger-pool",
      "there is no CiliumL2AnnouncementPolicy named ledger-l2"],
     changed(solved, {
         "ledger/services/phoenix-edge": None,
         "_/ciliumloadbalancerippools/ledger-pool": None,
         "_/ciliuml2announcementpolicies/ledger-l2": None,
         "kube-system/leases/cilium-l2announce-ledger.phoenix-edge": None,
     }), {}, table=OK_TABLE)

case(S, "pool has no serviceSelector and phoenix-internal gets an IP", 1,
     ["Service phoenix-internal was assigned external IP",
      "CiliumLoadBalancerIPPool ledger-pool has no spec.serviceSelector"],
     changed(solved, {
         "ledger/services/phoenix-internal": svc("phoenix-internal", "LoadBalancer", 8080, 8080, lb_ip="198.51.100.241"),
         "_/ciliumloadbalancerippools/ledger-pool": pool(selector=None),
     }), {}, table=OK_TABLE)

case(S, "pool CIDR wider than 198.51.100.240/28 (/24)", 1,
     "spec.blocks must allocate strictly within 198.51.100.240/28",
     changed(solved, {
         "_/ciliumloadbalancerippools/ledger-pool": pool(
             blocks=[{"cidr": "198.51.100.0/24"}],
             selector={"matchLabels": {"expose": "external"}},
         ),
     }), {}, table=OK_TABLE)

case(S, "pool disabled", 1, "ledger-pool is disabled",
     changed(solved, {
         "_/ciliumloadbalancerippools/ledger-pool": pool(
             disabled=True, selector={"matchLabels": {"expose": "external"}},
         ),
     }), {}, table=OK_TABLE)

case(S, "L2 policy sets externalIPs instead of loadBalancerIPs", 1,
     "must set spec.loadBalancerIPs: true",
     changed(solved, {
         "_/ciliuml2announcementpolicies/ledger-l2": l2(
             lb=False, ifaces=["^eth0$"],
             node_sel={"matchLabels": {"role": "edge"}},
             svc_sel={"matchLabels": {"expose": "external"}},
         ),
     }), {}, table=OK_TABLE)

case(S, "L2 policy omits nodeSelector (lets control-plane announce)", 1,
     "must restrict spec.nodeSelector to nodes labelled role=edge",
     changed(solved, {
         "_/ciliuml2announcementpolicies/ledger-l2": l2(
             ifaces=["^eth0$"], node_sel=None, svc_sel={"matchLabels": {"expose": "external"}},
         ),
     }), {}, table=OK_TABLE)

case(S, "L2 policy omits serviceSelector", 1,
     "must restrict spec.serviceSelector to Services labelled expose=external",
     changed(solved, {
         "_/ciliuml2announcementpolicies/ledger-l2": l2(
             ifaces=["^eth0$"], node_sel={"matchLabels": {"role": "edge"}}, svc_sel=None,
         ),
     }), {}, table=OK_TABLE)

case(S, "L2 policy omits interfaces", 1,
     "must list interface eth0 under spec.interfaces",
     changed(solved, {
         "_/ciliuml2announcementpolicies/ledger-l2": l2(
             ifaces=[], node_sel={"matchLabels": {"role": "edge"}},
             svc_sel={"matchLabels": {"expose": "external"}},
         ),
     }), {}, table=OK_TABLE)

case(S, "phoenix-edge uses manual spec.externalIPs", 1,
     "Service phoenix-edge sets spec.externalIPs",
     changed(solved, {
         "ledger/services/phoenix-edge": svc("phoenix-edge", "LoadBalancer", 80, 8080,
                                             labels={"expose": "external"}, nonce=False,
                                             ext_ips=[VIP], lb_ip=VIP),
     }), {}, table=OK_TABLE)

case(S, "phoenix-edge has wrong port (8080 instead of 80)", 1,
     "must expose TCP port 80 targeting port 8080",
     changed(solved, {
         "ledger/services/phoenix-edge": svc("phoenix-edge", "LoadBalancer", 8080, 8080,
                                             labels={"expose": "external"}, nonce=False, lb_ip=VIP),
     }), {}, table=OK_TABLE)

case(S, "L2 Lease held by control-plane instead of edge node", 1,
     "L2 announcement Lease is held by %s instead of an edge node" % CP,
     changed(solved, {
         "kube-system/leases/cilium-l2announce-ledger.phoenix-edge": lease("cilium-l2announce-ledger.phoenix-edge", CP),
     }), {}, table=OK_TABLE)

no_l2_table = (
    "*exec cilium-e2 *db/show l2-announce*\tIP               NetworkInterface\\n\n"
    "*exec cilium-cp *db/show l2-announce*\tIP               NetworkInterface\\n\n"
    "*exec deploy/wren-probe *http://%s/hostname*\tphoenix-api-7f8b-abcde\n"
) % VIP
case(S, "Cilium on holder is not announcing VIP on eth0", 1,
     "Cilium on %s is not announcing %s on eth0" % (E2, VIP),
     solved, {}, table=no_l2_table)

cp_leak_table = (
    "*exec cilium-e2 *db/show l2-announce*\tIP               NetworkInterface\\n%s   eth0\\n\n"
    "*exec cilium-cp *db/show l2-announce*\tIP               NetworkInterface\\n%s   eth0\\n\n"
    "*exec deploy/wren-probe *http://%s/hostname*\tphoenix-api-7f8b-abcde\n"
) % (VIP, VIP, VIP)
case(S, "control-plane also announcing VIP in L2 table", 1,
     "control-plane node %s is announcing %s over L2" % (CP, VIP),
     solved, {}, table=cp_leak_table)

http_fail_table = (
    "*exec cilium-e2 *db/show l2-announce*\tIP               NetworkInterface\\n%s   eth0\\n\n"
    "*exec cilium-cp *db/show l2-announce*\tIP               NetworkInterface\\n\n"
    "*exec deploy/wren-probe *http://%s/hostname*\t!1\n"
) % (VIP, VIP)
case(S, "HTTP probe to VIP does not reach phoenix-api", 1,
     "did not reach a phoenix-api pod",
     solved, {}, table=http_fail_table)

case(S, "role=edge added to control-plane", 1,
     "node label role=edge must remain on",
     changed(solved, {"_/nodes/" + CP: node(CP, {"role": "edge"})}), {}, table=OK_TABLE)

case(S, "Service phoenix-api modified", 1,
     "Service phoenix-api was changed or recreated",
     changed(solved, {"ledger/services/phoenix-api": svc("phoenix-api", "LoadBalancer", 8080, 8080)}),
     {}, table=OK_TABLE)

case(S, "cilium-config altered", 1,
     "cilium-config was changed",
     changed(solved, {"kube-system/configmaps/cilium-config": {
         "metadata": meta("cilium-config", "kube-system", nonce=False),
         "data": {"enable-l2-announcements": "false", "kube-proxy-replacement": "true", "enable-lb-ipam": "true"},
     }}), {}, table=OK_TABLE)

sys.exit(summary())

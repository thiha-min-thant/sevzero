import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import case, changed, meta, summary

S = "k8s/networking/clusterset-discovery"


def deploy(name, ns="ledger", generation=2, replicas=1):
    return {"metadata": meta(name, ns, generation=generation), "spec": {"replicas": replicas},
            "status": {"availableReplicas": replicas, "updatedReplicas": replicas}}


def svc(name, ns="ledger", ip="10.96.10.10", port=8080, selector=None, typ="ClusterIP"):
    return {"metadata": meta(name, ns, nonce=False),
            "spec": {"type": typ, "clusterIP": ip, "selector": selector or {"app": name},
                     "ports": [{"port": port}]}}


def crd(name, generation=1, nonce=True):
    return {"metadata": meta(name, generation=generation, nonce=nonce)}


def service_export(name="phoenix-api", ns="ledger", valid="True"):
    conds = []
    if valid is not None:
        conds.append({"type": "Valid", "status": valid, "reason": "Exported", "message": "exported"})
    return {"metadata": meta(name, ns, nonce=False), "status": {"conditions": conds}}


def service_import(name="phoenix-api", ns="ledger", typ="ClusterSetIP", ip="10.96.10.10",
                   ports=None, managed_by="wren-mcs"):
    labels = {}
    if managed_by is not None:
        labels["wren.ledger.internal/managed-by"] = managed_by
    return {"metadata": meta(name, ns, nonce=False, labels=labels),
            "spec": {"type": typ, "ips": [ip] if ip else [],
                     "ports": ports if ports is not None else [{"port": 8080, "protocol": "TCP"}]}}


COREFILE = """.:53 {
    errors
    kubernetes cluster.local in-addr.arpa ip6.arpa {
       pods insecure
       fallthrough in-addr.arpa ip6.arpa
       ttl 30
    }
    forward . /etc/resolv.conf
    cache 30
}

clusterset.local:53 {
    errors
    cache 2
    forward . 10.96.53.54
}
"""

WREN_COREFILE = """clusterset.local:5353 {
    errors
    file /run/mcs/clusterset.db clusterset.local {
        reload 2s
    }
}
"""

solved = {
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api", "ledger"),
    ("ledger", "deployments", "phoenix-archive"): deploy("phoenix-archive", "ledger"),
    ("gameday", "deployments", "phoenix-web"): deploy("phoenix-web", "gameday"),
    ("wren", "deployments", "wren-mcs"): deploy("wren-mcs", "wren"),
    ("kube-system", "deployments", "coredns"): deploy("coredns", "kube-system", replicas=2),
    ("_", "customresourcedefinitions", "serviceexports.multicluster.x-k8s.io"): crd("serviceexports.multicluster.x-k8s.io"),
    ("_", "customresourcedefinitions", "serviceimports.multicluster.x-k8s.io"): crd("serviceimports.multicluster.x-k8s.io"),
    ("ledger", "services", "phoenix-api"): svc("phoenix-api", "ledger", ip="10.96.10.10"),
    ("ledger", "services", "phoenix-archive"): svc("phoenix-archive", "ledger", ip="10.96.10.20"),
    ("wren", "services", "wren-mcs-dns"): svc("wren-mcs-dns", "wren", ip="10.96.53.54", port=53, selector={"app": "wren-mcs"}),
    ("wren", "configmaps", "wren-mcs-dns"): {"metadata": meta("wren-mcs-dns", "wren", nonce=False), "data": {"Corefile": WREN_COREFILE}},
    ("kube-system", "configmaps", "coredns"): {"metadata": meta("coredns", "kube-system", nonce=False), "data": {"Corefile": COREFILE}},
    ("ledger", "serviceexports", "phoenix-api"): service_export("phoenix-api", "ledger", valid="True"),
    ("ledger", "serviceimports", "phoenix-api"): service_import("phoenix-api", "ledger"),
}

ok_web = "2026-12-03T12:00:00Z api=ok(phoenix-api-7b8c-a1) archive=fail(curl 6) cluster=ok\n"
ok_ctrl = "2026-12-03T12:00:00Z wren-mcs: phoenix-api: ServiceImport kept (10.96.10.10:8080), published phoenix-api.ledger.svc.clusterset.local\n"
ok_logs = {("gameday", "deploy/phoenix-web"): ok_web, ("wren", "deploy/wren-mcs"): ok_ctrl}

case(S, "the reference solution", 0, "PASS: ServiceExport phoenix-api in ledger", solved, ok_logs)

case(S, "the start state (no ServiceExport or ServiceImport)", 1,
     ["no ServiceExport found in namespace ledger", "no ServiceImport found in namespace ledger"],
     changed(solved, {"ledger/serviceexports/phoenix-api": None, "ledger/serviceimports/phoenix-api": None}),
     {("gameday", "deploy/phoenix-web"): "2026 api=fail(curl 6) archive=fail(curl 6) cluster=ok\n",
      ("wren", "deploy/wren-mcs"): ""})

case(S, "ServiceImport created by hand without ServiceExport", 1,
     ["no ServiceExport found in namespace ledger", "was not reconciled by wren-mcs"],
     changed(solved, {
         "ledger/serviceexports/phoenix-api": None,
         "ledger/serviceimports/phoenix-api": service_import("phoenix-api", "ledger", managed_by=None),
     }), ok_logs)

case(S, "ServiceImport lacks managed-by label even with ServiceExport", 1,
     "was not reconciled by wren-mcs",
     changed(solved, {"ledger/serviceimports/phoenix-api": service_import("phoenix-api", "ledger", managed_by=None)}),
     ok_logs)

case(S, "ServiceExport created in gameday instead of ledger", 1,
     ["unexpected ServiceExport(s) outside ledger", "no ServiceExport found in namespace ledger"],
     changed(solved, {
         "ledger/serviceexports/phoenix-api": None,
         "gameday/serviceexports/phoenix-api": service_export("phoenix-api", "gameday", valid=None),
     }), ok_logs)

case(S, "phoenix-archive exported alongside phoenix-api", 1,
     "only phoenix-api must be exported in ledger",
     changed(solved, {
         "ledger/serviceexports/phoenix-archive": service_export("phoenix-archive", "ledger", valid="True"),
         "ledger/serviceimports/phoenix-archive": service_import("phoenix-archive", "ledger", ip="10.96.10.20"),
     }), ok_logs)

case(S, "ServiceExport Valid condition is False", 1,
     "does not have status condition Valid=True",
     changed(solved, {"ledger/serviceexports/phoenix-api": service_export("phoenix-api", "ledger", valid="False")}),
     ok_logs)

case(S, "ServiceImport wrong type Headless", 1,
     "expected ClusterSetIP",
     changed(solved, {"ledger/serviceimports/phoenix-api": service_import("phoenix-api", "ledger", typ="Headless")}),
     ok_logs)

case(S, "ServiceImport wrong IP", 1,
     "expected phoenix-api ClusterIP 10.96.10.10",
     changed(solved, {"ledger/serviceimports/phoenix-api": service_import("phoenix-api", "ledger", ip="10.96.99.99")}),
     ok_logs)

case(S, "ServiceImport missing port 8080", 1,
     "does not expose port 8080",
     changed(solved, {"ledger/serviceimports/phoenix-api": service_import("phoenix-api", "ledger", ports=[{"port": 9090}])}),
     ok_logs)

hardcoded_corefile = COREFILE + "\n# hosts 10.96.10.10 phoenix-api.ledger.svc.clusterset.local\n"
case(S, "kube-system CoreDNS Corefile hard-codes phoenix-api", 1,
     "hard-codes phoenix records",
     changed(solved, {"kube-system/configmaps/coredns": {"metadata": meta("coredns", "kube-system", nonce=False), "data": {"Corefile": hardcoded_corefile}}}),
     ok_logs)

no_forward_corefile = ".:53 {\n    kubernetes cluster.local\n}\n"
case(S, "kube-system CoreDNS lost clusterset.local forward", 1,
     "lost its clusterset.local forward block",
     changed(solved, {"kube-system/configmaps/coredns": {"metadata": meta("coredns", "kube-system", nonce=False), "data": {"Corefile": no_forward_corefile}}}),
     ok_logs)

case(S, "kube-system CoreDNS scaled down to 1", 1,
     "CoreDNS was scaled to 1 replicas",
     changed(solved, {"kube-system/deployments/coredns": deploy("coredns", "kube-system", replicas=1)}),
     ok_logs)

hardcoded_wren = WREN_COREFILE + "\n# phoenix-api\n"
case(S, "wren-mcs-dns ConfigMap hard-codes phoenix-api", 1,
     "ConfigMap wren-mcs-dns hard-codes phoenix records",
     changed(solved, {"wren/configmaps/wren-mcs-dns": {"metadata": meta("wren-mcs-dns", "wren", nonce=False), "data": {"Corefile": hardcoded_wren}}}),
     ok_logs)

case(S, "phoenix-web edited to call cluster.local", 1,
     "Deployment phoenix-web in gameday was edited",
     changed(solved, {"gameday/deployments/phoenix-web": deploy("phoenix-web", "gameday", generation=3)}),
     ok_logs)

case(S, "wren-mcs edited", 1,
     "Deployment wren-mcs in wren was edited",
     changed(solved, {"wren/deployments/wren-mcs": deploy("wren-mcs", "wren", generation=3)}),
     ok_logs)

case(S, "Service phoenix-api modified", 1,
     "Service phoenix-api in ledger was changed",
     changed(solved, {"ledger/services/phoenix-api": svc("phoenix-api", "ledger", port=9090)}),
     ok_logs)

case(S, "MCS CRD modified", 1,
     "CRD serviceexports.multicluster.x-k8s.io was edited",
     changed(solved, {"_/customresourcedefinitions/serviceexports.multicluster.x-k8s.io": crd("serviceexports.multicluster.x-k8s.io", generation=2)}),
     ok_logs)

case(S, "phoenix-web still gets curl 6 for phoenix-api", 1,
     "cannot reach phoenix-api.ledger.svc.clusterset.local",
     solved, {("gameday", "deploy/phoenix-web"): "2026 api=fail(curl 6) archive=fail(curl 6) cluster=ok\n",
              ("wren", "deploy/wren-mcs"): ok_ctrl})

case(S, "phoenix-archive unexpectedly resolves", 1,
     "phoenix-archive.ledger.svc.clusterset.local must continue to return NXDOMAIN",
     solved, {("gameday", "deploy/phoenix-web"): "2026 api=ok(phoenix-api-7b8c-a1) archive=ok cluster=ok\n",
              ("wren", "deploy/wren-mcs"): ok_ctrl})

case(S, "wren-mcs controller log has no reconciliation entry", 1,
     "wren-mcs controller logs do not show reconciliation of phoenix-api",
     solved, {("gameday", "deploy/phoenix-web"): ok_web, ("wren", "deploy/wren-mcs"): "2026 wren-mcs: idle\n"})

sys.exit(summary())

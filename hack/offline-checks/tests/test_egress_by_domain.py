import hashlib
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/networking/egress-by-domain"
COREFILE = ".:53 {\n    kubernetes cluster.local\n}\npartner.internal:53 {\n    hosts {\n        198.51.100.10 rates.feeds.partner.internal\n    }\n}\n"
COREFILE_HASH = hashlib.sha256((NONCE + ":" + COREFILE.rstrip("\n")).encode()).hexdigest()


def deploy(name, ns="ledger", replicas=1, generation=2, nonce=True):
    return {
        "metadata": meta(name, ns, nonce=nonce, generation=generation, labels={"app": name}),
        "spec": {"replicas": replicas},
    }


def cnp(
    name="reporter-egress",
    selector=None,
    egress=None,
):
    if selector is None:
        selector = {"matchLabels": {"app": "phoenix-reporter"}}
    if egress is None:
        egress = [
            {
                "toEndpoints": [{"matchLabels": {"io.kubernetes.pod.namespace": "kube-system", "k8s-app": "kube-dns"}}],
                "toPorts": [{"ports": [{"port": "53", "protocol": "ANY"}], "rules": {"dns": [{"matchPattern": "*"}]}}],
            },
            {
                "toFQDNs": [{"matchPattern": "*.feeds.partner.internal"}],
                "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}],
            },
        ]
    return {
        "apiVersion": "cilium.io/v2",
        "kind": "CiliumNetworkPolicy",
        "metadata": meta(name, "ledger", nonce=False),
        "spec": {"endpointSelector": selector, "egress": egress},
    }


BASE_OBJS = {
    ("_", "namespaces", "ledger"): {
        "metadata": meta("ledger", nonce=False, annotations={"ledger.internal/corefile": COREFILE_HASH}),
    },
    ("kube-system", "daemonsets", "cilium"): {
        "metadata": meta("cilium", "kube-system", nonce=False),
        "status": {"numberReady": 1},
    },
    ("kube-system", "configmaps", "coredns"): {
        "metadata": meta("coredns", "kube-system", nonce=False),
        "data": {"Corefile": COREFILE},
    },
    ("ledger", "deployments", "phoenix-reporter"): deploy("phoenix-reporter"),
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web"),
    ("wren", "deployments", "wren-partner"): deploy("wren-partner", ns="wren"),
    ("ledger", "ciliumnetworkpolicy", "reporter-egress"): cnp(),
}

GOOD_REP = (
    "2026-12-03T12:01:00Z rates8080=200 quotes8080=200 rates9090=000 admin=000 vendor=000\n"
    "2026-12-03T12:01:05Z rates8080=200 quotes8080=200 rates9090=000 admin=000 vendor=000\n"
)
GOOD_WEB = "2026-12-03T12:01:05Z vendor=200\n"
BASE_LOGS = {
    ("ledger", "deploy/phoenix-reporter"): GOOD_REP,
    ("ledger", "deploy/phoenix-web"): GOOD_WEB,
}

case(S, "the reference solution", 0, "PASS: reporter-egress restricts phoenix-reporter", BASE_OBJS, BASE_LOGS)
case(S, "k8s-prefixed labels and trailing dot on matchPattern", 0, "PASS",
     changed(BASE_OBJS, {
         "ledger/ciliumnetworkpolicy/reporter-egress": cnp(
             selector={"matchLabels": {"k8s:app": "phoenix-reporter"}},
             egress=[
                 {
                     "toEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "kube-system", "k8s:k8s-app": "kube-dns"}}],
                     "toPorts": [{"ports": [{"port": "53", "protocol": "UDP"}], "rules": {"dns": [{"matchPattern": "*.feeds.partner.internal"}]}}],
                 },
                 {
                     "toFQDNs": [{"matchPattern": "*.feeds.partner.internal."}],
                     "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}],
                 },
             ],
         )
     }), BASE_LOGS)

case(S, "the start state (no policy)", 1, "there is no CiliumNetworkPolicy reporter-egress in ledger",
     changed(BASE_OBJS, {"ledger/ciliumnetworkpolicy/reporter-egress": None}),
     {
         ("ledger", "deploy/phoenix-reporter"): "2026-12-03T12:00:00Z rates8080=200 quotes8080=200 rates9090=200 admin=200 vendor=200\n",
         ("ledger", "deploy/phoenix-web"): GOOD_WEB,
     })
case(S, "empty endpointSelector selects all pods", 1, "must select only app=phoenix-reporter",
     changed(BASE_OBJS, {"ledger/ciliumnetworkpolicy/reporter-egress": cnp(selector={})}),
     {("ledger", "deploy/phoenix-reporter"): GOOD_REP, ("ledger", "deploy/phoenix-web"): "2026-12-03T12:01:05Z vendor=000\n"})
case(S, "hard-coded IPs with toCIDR", 1, "uses toCIDR/toCIDRSet",
     changed(BASE_OBJS, {
         "ledger/ciliumnetworkpolicy/reporter-egress": cnp(egress=[
             {
                 "toEndpoints": [{"matchLabels": {"io.kubernetes.pod.namespace": "kube-system", "k8s-app": "kube-dns"}}],
                 "toPorts": [{"ports": [{"port": "53", "protocol": "ANY"}], "rules": {"dns": [{"matchPattern": "*"}]}}],
             },
             {
                 "toCIDR": ["198.51.100.10/32", "198.51.100.11/32"],
                 "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}],
             },
         ])
     }), BASE_LOGS, not_text="no destination selector")
case(S, "toEntities world shortcut", 1, "uses toEntities",
     changed(BASE_OBJS, {
         "ledger/ciliumnetworkpolicy/reporter-egress": cnp(egress=[
             {
                 "toEndpoints": [{"matchLabels": {"io.kubernetes.pod.namespace": "kube-system", "k8s-app": "kube-dns"}}],
                 "toPorts": [{"ports": [{"port": "53", "protocol": "ANY"}], "rules": {"dns": [{"matchPattern": "*"}]}}],
             },
             {"toEntities": ["world"], "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}]},
         ])
     }), BASE_LOGS)
case(S, "toFQDNs too wide (*.partner.internal)", 1, "unexpected toFQDNs entries",
     changed(BASE_OBJS, {
         "ledger/ciliumnetworkpolicy/reporter-egress": cnp(egress=[
             {
                 "toEndpoints": [{"matchLabels": {"io.kubernetes.pod.namespace": "kube-system", "k8s-app": "kube-dns"}}],
                 "toPorts": [{"ports": [{"port": "53", "protocol": "ANY"}], "rules": {"dns": [{"matchPattern": "*"}]}}],
             },
             {"toFQDNs": [{"matchPattern": "*.partner.internal"}], "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}]},
         ])
     }), BASE_LOGS)
case(S, "toFQDNs lists matchName instead of wildcard matchPattern", 1, "unexpected toFQDNs entries",
     changed(BASE_OBJS, {
         "ledger/ciliumnetworkpolicy/reporter-egress": cnp(egress=[
             {
                 "toEndpoints": [{"matchLabels": {"io.kubernetes.pod.namespace": "kube-system", "k8s-app": "kube-dns"}}],
                 "toPorts": [{"ports": [{"port": "53", "protocol": "ANY"}], "rules": {"dns": [{"matchPattern": "*"}]}}],
             },
             {"toFQDNs": [{"matchName": "rates.feeds.partner.internal"}, {"matchName": "quotes.feeds.partner.internal"}],
              "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}]},
         ])
     }), BASE_LOGS)
case(S, "toFQDNs rule missing toPorts restriction", 1, "toFQDNs rule must restrict toPorts to TCP port 8080 only",
     changed(BASE_OBJS, {
         "ledger/ciliumnetworkpolicy/reporter-egress": cnp(egress=[
             {
                 "toEndpoints": [{"matchLabels": {"io.kubernetes.pod.namespace": "kube-system", "k8s-app": "kube-dns"}}],
                 "toPorts": [{"ports": [{"port": "53", "protocol": "ANY"}], "rules": {"dns": [{"matchPattern": "*"}]}}],
             },
             {"toFQDNs": [{"matchPattern": "*.feeds.partner.internal"}]},
         ])
     }), BASE_LOGS)
case(S, "toFQDNs rule allows extra port 9090", 1, "toFQDNs rule must restrict toPorts to TCP port 8080 only",
     changed(BASE_OBJS, {
         "ledger/ciliumnetworkpolicy/reporter-egress": cnp(egress=[
             {
                 "toEndpoints": [{"matchLabels": {"io.kubernetes.pod.namespace": "kube-system", "k8s-app": "kube-dns"}}],
                 "toPorts": [{"ports": [{"port": "53", "protocol": "ANY"}], "rules": {"dns": [{"matchPattern": "*"}]}}],
             },
             {"toFQDNs": [{"matchPattern": "*.feeds.partner.internal"}],
              "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}, {"port": "9090", "protocol": "TCP"}]}]},
         ])
     }), BASE_LOGS)
case(S, "DNS rule missing rules.dns L7 visibility", 1, "has no rules.dns entry",
     changed(BASE_OBJS, {
         "ledger/ciliumnetworkpolicy/reporter-egress": cnp(egress=[
             {
                 "toEndpoints": [{"matchLabels": {"io.kubernetes.pod.namespace": "kube-system", "k8s-app": "kube-dns"}}],
                 "toPorts": [{"ports": [{"port": "53", "protocol": "ANY"}]}],
             },
             {"toFQDNs": [{"matchPattern": "*.feeds.partner.internal"}], "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}]},
         ])
     }), BASE_LOGS)
case(S, "DNS rule has no destination selector (port 53 open to world)", 1, "egress rule with no destination selector",
     changed(BASE_OBJS, {
         "ledger/ciliumnetworkpolicy/reporter-egress": cnp(egress=[
             {"toPorts": [{"ports": [{"port": "53", "protocol": "ANY"}], "rules": {"dns": [{"matchPattern": "*"}]}}]},
             {"toFQDNs": [{"matchPattern": "*.feeds.partner.internal"}], "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}]},
         ])
     }), BASE_LOGS)
case(S, "extra toEndpoints entry selecting wren-partner", 1, "does not select only kube-dns in kube-system",
     changed(BASE_OBJS, {
         "ledger/ciliumnetworkpolicy/reporter-egress": cnp(egress=[
             {
                 "toEndpoints": [
                     {"matchLabels": {"io.kubernetes.pod.namespace": "kube-system", "k8s-app": "kube-dns"}},
                     {"matchLabels": {"io.kubernetes.pod.namespace": "wren", "app": "wren-partner"}},
                 ],
                 "toPorts": [{"ports": [{"port": "53", "protocol": "ANY"}], "rules": {"dns": [{"matchPattern": "*"}]}}],
             },
             {"toFQDNs": [{"matchPattern": "*.feeds.partner.internal"}], "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}]},
         ])
     }), BASE_LOGS)
case(S, "extra CiliumNetworkPolicy in ledger", 1, "unexpected CiliumNetworkPolicy in ledger",
     changed(BASE_OBJS, {"ledger/ciliumnetworkpolicy/extra": cnp(name="extra")}), BASE_LOGS)
case(S, "extra Kubernetes NetworkPolicy in ledger", 1, "unexpected Kubernetes NetworkPolicy in ledger",
     changed(BASE_OBJS, {"ledger/networkpolicies/allow-all": {"metadata": meta("allow-all", "ledger", nonce=False)}}), BASE_LOGS)
case(S, "CiliumClusterwideNetworkPolicy added", 1, "unexpected CiliumClusterwideNetworkPolicy",
     changed(BASE_OBJS, {"default/ciliumclusterwidenetworkpolicy/allow-all": {"metadata": meta("allow-all", nonce=False)}}), BASE_LOGS)
case(S, "CoreDNS ConfigMap edited", 1, "CoreDNS ConfigMap in kube-system was changed",
     changed(BASE_OBJS, {"kube-system/configmaps/coredns": {"metadata": meta("coredns", "kube-system", nonce=False), "data": {"Corefile": "edited"}}}),
     BASE_LOGS)
case(S, "phoenix-reporter Deployment edited", 1, "Deployment phoenix-reporter in ledger was edited",
     changed(BASE_OBJS, {"ledger/deployments/phoenix-reporter": deploy("phoenix-reporter", generation=3)}), BASE_LOGS)
case(S, "wren-partner Deployment edited", 1, "Deployment wren-partner in wren was edited",
     changed(BASE_OBJS, {"wren/deployments/wren-partner": deploy("wren-partner", ns="wren", generation=3)}), BASE_LOGS)
case(S, "Cilium removed or not ready", 1, "the Cilium agent",
     changed(BASE_OBJS, {"kube-system/daemonsets/cilium": {"metadata": meta("cilium", "kube-system", nonce=False), "status": {"numberReady": 0}}}),
     BASE_LOGS)
case(S, "port 9090 still open on rates.feeds.partner.internal", 1, "phoenix-reporter must log rates8080=200 quotes8080=200 rates9090=000 admin=000 vendor=000",
     BASE_OBJS,
     {
         ("ledger", "deploy/phoenix-reporter"): (
             "2026-12-03T12:01:00Z rates8080=200 quotes8080=200 rates9090=200 admin=000 vendor=000\n"
             "2026-12-03T12:01:05Z rates8080=200 quotes8080=200 rates9090=200 admin=000 vendor=000\n"
         ),
         ("ledger", "deploy/phoenix-web"): GOOD_WEB,
     })
case(S, "only 1 of last 2 reporter lines matches", 1, "two consecutive lines, matched 1",
     BASE_OBJS,
     {
         ("ledger", "deploy/phoenix-reporter"): (
             "2026-12-03T12:01:00Z rates8080=200 quotes8080=200 rates9090=200 admin=200 vendor=200\n"
             "2026-12-03T12:01:05Z rates8080=200 quotes8080=200 rates9090=000 admin=000 vendor=000\n"
         ),
         ("ledger", "deploy/phoenix-web"): GOOD_WEB,
     })
case(S, "phoenix-web broken by policy", 1, "phoenix-web must stay able to reach status.vendor.internal",
     BASE_OBJS,
     {
         ("ledger", "deploy/phoenix-reporter"): GOOD_REP,
         ("ledger", "deploy/phoenix-web"): "2026-12-03T12:01:05Z vendor=000\n",
     })

sys.exit(summary())

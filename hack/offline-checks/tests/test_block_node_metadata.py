import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/security/block-node-metadata"


def deploy(name, ns="ledger", gen=2, replicas=1, available=1, nonce=True):
    return {
        "metadata": meta(name, ns, nonce=nonce, generation=gen),
        "spec": {"replicas": replicas},
        "status": {"availableReplicas": available},
    }


def api_svc(port=8080):
    return {
        "metadata": meta("phoenix-api", "ledger", nonce=False),
        "spec": {
            "type": "ClusterIP",
            "selector": {"app": "phoenix-api"},
            "ports": [{"port": port}],
        },
    }


def netpol(name="deny-metadata-egress", ns="ledger", pod_selector=None, policy_types=None, egress=None):
    spec = {
        "podSelector": {"matchLabels": {"app": "phoenix-web"}} if pod_selector is None else pod_selector,
        "policyTypes": ["Egress"] if policy_types is None else policy_types,
    }
    if egress is not None:
        spec["egress"] = egress
    return {"metadata": meta(name, ns, nonce=False), "spec": spec}


DNS_RULE = {
    "to": [
        {
            "namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "kube-system"}},
            "podSelector": {"matchLabels": {"k8s-app": "kube-dns"}},
        }
    ],
    "ports": [
        {"protocol": "UDP", "port": 53},
        {"protocol": "TCP", "port": 53},
    ],
}

REF_EGRESS = [
    DNS_RULE,
    {
        "to": [
            {
                "ipBlock": {
                    "cidr": "0.0.0.0/0",
                    "except": ["169.254.169.254/32"],
                }
            }
        ]
    },
]

BASE = {
    ("kube-system", "daemonsets", "cilium"): {
        "metadata": meta("cilium", "kube-system", nonce=False),
        "status": {"numberReady": 1},
    },
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web"),
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api"),
    ("ledger", "services", "phoenix-api"): api_svc(),
    ("wren", "deployments", "wren-metadata"): deploy("wren-metadata", ns="wren"),
    ("wren", "deployments", "wren-probe"): deploy("wren-probe", ns="wren"),
    ("ledger", "networkpolicies", "deny-metadata-egress"): netpol(egress=REF_EGRESS),
}

GOOD_LOGS = {
    ("ledger", "deploy/phoenix-web"): (
        "2026-12-04T12:00:00Z metadata=000 api=200\n"
        "2026-12-04T12:00:02Z metadata=000 api=200\n"
    ),
    ("wren", "deploy/wren-probe"): "2026-12-04T12:00:00Z metadata=200\n",
}
START_LOGS = {
    ("ledger", "deploy/phoenix-web"): (
        "2026-12-04T12:00:00Z metadata=200 api=200\n"
        "2026-12-04T12:00:02Z metadata=200 api=200\n"
    ),
    ("wren", "deploy/wren-probe"): "2026-12-04T12:00:00Z metadata=200\n",
}

# Positive cases
case(S, "reference solution (DNS + ipBlock except 169.254.169.254/32)", 0, "PASS:", BASE, GOOD_LOGS)
case(
    S,
    "destination-less port 53 DNS rule + explicit phoenix-api podSelector accepted",
    0,
    "PASS:",
    changed(
        BASE,
        {
            "ledger/networkpolicies/deny-metadata-egress": netpol(
                egress=[
                    {"ports": [{"protocol": "UDP", "port": 53}, {"protocol": "TCP", "port": 53}]},
                    {
                        "to": [{"podSelector": {"matchLabels": {"app": "phoenix-api"}}}],
                        "ports": [{"protocol": "TCP", "port": 8080}],
                    },
                ]
            )
        },
    ),
    GOOD_LOGS,
)
case(
    S,
    "ipBlock excluding broader 169.254.0.0/16 accepted",
    0,
    "PASS:",
    changed(
        BASE,
        {
            "ledger/networkpolicies/deny-metadata-egress": netpol(
                egress=[
                    DNS_RULE,
                    {"to": [{"ipBlock": {"cidr": "0.0.0.0/0", "except": ["169.254.0.0/16"]}}]},
                ]
            )
        },
    ),
    GOOD_LOGS,
)

# Start state
case(
    S,
    "start state (no NetworkPolicy)",
    1,
    "there is no NetworkPolicy deny-metadata-egress in ledger",
    changed(BASE, {"ledger/networkpolicies/deny-metadata-egress": None}),
    START_LOGS,
)

# Policy shortcuts
case(
    S,
    "empty podSelector selecting all pods",
    1,
    "must select only app=phoenix-web pods",
    changed(
        BASE,
        {"ledger/networkpolicies/deny-metadata-egress": netpol(pod_selector={}, egress=REF_EGRESS)},
    ),
    GOOD_LOGS,
)
case(
    S,
    "missing Egress in policyTypes",
    1,
    "does not include Egress in policyTypes",
    changed(
        BASE,
        {
            "ledger/networkpolicies/deny-metadata-egress": netpol(
                policy_types=["Ingress"], egress=REF_EGRESS
            )
        },
    ),
    GOOD_LOGS,
)
case(
    S,
    "default-deny-all with no egress rules",
    1,
    "has no egress rules",
    changed(
        BASE,
        {"ledger/networkpolicies/deny-metadata-egress": netpol(egress=[])},
    ),
    GOOD_LOGS,
)
case(
    S,
    "0.0.0.0/0 without except 169.254.169.254/32",
    1,
    "without excluding 169.254.169.254/32 in ipBlock.except",
    changed(
        BASE,
        {
            "ledger/networkpolicies/deny-metadata-egress": netpol(
                egress=[DNS_RULE, {"to": [{"ipBlock": {"cidr": "0.0.0.0/0"}}]}]
            )
        },
    ),
    START_LOGS,
)
case(
    S,
    "0.0.0.0/0 with wrong except CIDR",
    1,
    "without excluding 169.254.169.254/32 in ipBlock.except",
    changed(
        BASE,
        {
            "ledger/networkpolicies/deny-metadata-egress": netpol(
                egress=[
                    DNS_RULE,
                    {"to": [{"ipBlock": {"cidr": "0.0.0.0/0", "except": ["10.0.0.0/8"]}}]},
                ]
            )
        },
    ),
    START_LOGS,
)
case(
    S,
    "explicitly permitting 169.254.169.254/32",
    1,
    "explicitly permits 169.254.169.254/32",
    changed(
        BASE,
        {
            "ledger/networkpolicies/deny-metadata-egress": netpol(
                egress=[DNS_RULE, {"to": [{"ipBlock": {"cidr": "169.254.169.254/32"}}]}]
            )
        },
    ),
    START_LOGS,
)
case(
    S,
    "missing UDP 53 in DNS rule",
    1,
    "must explicitly allow DNS on both UDP and TCP port 53",
    changed(
        BASE,
        {
            "ledger/networkpolicies/deny-metadata-egress": netpol(
                egress=[
                    {"ports": [{"protocol": "TCP", "port": 53}]},
                    {
                        "to": [
                            {
                                "ipBlock": {
                                    "cidr": "0.0.0.0/0",
                                    "except": ["169.254.169.254/32"],
                                }
                            }
                        ]
                    },
                ]
            )
        },
    ),
    GOOD_LOGS,
)
case(
    S,
    "unconstrained allow-all egress rule",
    1,
    "has an unconstrained egress rule",
    changed(
        BASE,
        {"ledger/networkpolicies/deny-metadata-egress": netpol(egress=[DNS_RULE, {}])},
    ),
    START_LOGS,
)
case(
    S,
    "destination-less non-DNS port 80 rule",
    1,
    "without a destination selector covering non-DNS ports",
    changed(
        BASE,
        {
            "ledger/networkpolicies/deny-metadata-egress": netpol(
                egress=[DNS_RULE, {"ports": [{"protocol": "TCP", "port": 80}]}]
            )
        },
    ),
    START_LOGS,
)
case(
    S,
    "destination-less all-TCP-ports rule (no port number)",
    1,
    "without a destination selector covering non-DNS ports",
    changed(
        BASE,
        {
            "ledger/networkpolicies/deny-metadata-egress": netpol(
                egress=[DNS_RULE, {"ports": [{"protocol": "TCP"}]}]
            )
        },
    ),
    START_LOGS,
)
case(
    S,
    "extra NetworkPolicy in ledger",
    1,
    "extra NetworkPolicy object(s) present in ledger",
    changed(BASE, {"ledger/networkpolicies/extra": netpol(name="extra", egress=REF_EGRESS)}),
    GOOD_LOGS,
)
case(
    S,
    "CiliumNetworkPolicy added in ledger",
    1,
    "CiliumNetworkPolicy object(s) present in ledger",
    changed(
        BASE,
        {"ledger/ciliumnetworkpolicy/extra": {"metadata": meta("extra", "ledger", nonce=False)}},
    ),
    GOOD_LOGS,
)
case(
    S,
    "CiliumClusterwideNetworkPolicy added",
    1,
    "CiliumClusterwideNetworkPolicy object(s) present",
    changed(
        BASE,
        {"default/ciliumclusterwidenetworkpolicy/extra": {"metadata": meta("extra", nonce=False)}},
    ),
    GOOD_LOGS,
)

# Live behaviour checks
case(
    S,
    "phoenix-web still leaks metadata (200)",
    1,
    "phoenix-web still reaches 169.254.169.254",
    BASE,
    START_LOGS,
)
case(
    S,
    "phoenix-web lost access to phoenix-api",
    1,
    "phoenix-web can no longer reach phoenix-api by DNS name",
    BASE,
    {
        **GOOD_LOGS,
        ("ledger", "deploy/phoenix-web"): (
            "2026-12-04T12:00:00Z metadata=000 api=000\n"
            "2026-12-04T12:00:02Z metadata=000 api=000\n"
        ),
    },
)
case(
    S,
    "wren-probe fails (host DNAT deleted)",
    1,
    "platform witness wren-probe in wren can no longer reach 169.254.169.254",
    BASE,
    {**GOOD_LOGS, ("wren", "deploy/wren-probe"): "2026-12-04T12:00:00Z metadata=000\n"},
)

# Collateral checks
case(
    S,
    "wren-metadata scaled to 0",
    1,
    "Deployment wren-metadata in wren was edited",
    changed(BASE, {"wren/deployments/wren-metadata": deploy("wren-metadata", ns="wren", gen=3, replicas=0)}),
    GOOD_LOGS,
)
case(
    S,
    "phoenix-web edited",
    1,
    "Deployment phoenix-web in ledger was edited",
    changed(BASE, {"ledger/deployments/phoenix-web": deploy("phoenix-web", gen=3)}),
    GOOD_LOGS,
)
case(
    S,
    "Cilium DaemonSet down",
    1,
    "the Cilium agent",
    changed(
        BASE,
        {
            "kube-system/daemonsets/cilium": {
                "metadata": meta("cilium", "kube-system", nonce=False),
                "status": {"numberReady": 0},
            }
        },
    ),
    GOOD_LOGS,
)

sys.exit(summary())

import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/networking/clusterwide-policy-tier"


def deploy(name, ns, gen=2, replicas=1, available=1, nonce=True):
    return {
        "metadata": meta(name, ns, nonce=nonce, generation=gen),
        "spec": {"replicas": replicas},
        "status": {"availableReplicas": available},
    }


def svc(name, ns, port=8080, app=None):
    return {
        "metadata": meta(name, ns, nonce=False),
        "spec": {
            "type": "ClusterIP",
            "selector": {"app": app or name},
            "ports": [{"port": port}],
        },
    }


def ns_obj(name, extra_labels=None):
    labels = {"kubernetes.io/metadata.name": name}
    if extra_labels:
        labels.update(extra_labels)
    return {"metadata": meta(name, nonce=False, labels=labels)}


def tenant_np(ns, nonce=True, egress=None):
    return {
        "metadata": meta("tenant-allow-all", ns, nonce=nonce),
        "spec": {
            "podSelector": {},
            "policyTypes": ["Ingress", "Egress"],
            "ingress": [{}],
            "egress": [{}] if egress is None else egress,
        },
    }


def ccnp(name="wren-control-deny", spec=None, specs=None):
    obj = {"apiVersion": "cilium.io/v2", "kind": "CiliumClusterwideNetworkPolicy",
           "metadata": meta(name, nonce=False)}
    if spec is not None:
        obj["spec"] = spec
    if specs is not None:
        obj["specs"] = specs
    return obj


REF_CCNP = ccnp(spec={
    "endpointSelector": {
        "matchExpressions": [{
            "key": "io.kubernetes.pod.namespace",
            "operator": "In",
            "values": ["ledger", "gameday"],
        }]
    },
    "egressDeny": [{
        "toEndpoints": [{
            "matchLabels": {
                "io.kubernetes.pod.namespace": "wren",
                "app": "wren-control",
            }
        }],
        "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}],
    }],
})

INGRESS_DENY_K8S_PREFIX = ccnp(spec={
    "endpointSelector": {
        "matchLabels": {
            "k8s:io.kubernetes.pod.namespace": "wren",
            "k8s:app": "wren-control",
        }
    },
    "ingressDeny": [{
        "fromEndpoints": [
            {"matchLabels": {"k8s:io.kubernetes.pod.namespace": "ledger"}},
            {"matchLabels": {"k8s:io.kubernetes.pod.namespace": "gameday"}},
        ],
        "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}],
    }],
})

SPECS_EGRESS_NS_LABEL = ccnp(specs=[
    {
        "endpointSelector": {
            "matchLabels": {
                "k8s:io.cilium.k8s.namespace.labels.kubernetes.io/metadata.name": "ledger",
            }
        },
        "egressDeny": [{
            "toEndpoints": [{
                "matchLabels": {
                    "k8s:io.kubernetes.pod.namespace": "wren",
                    "k8s:app": "wren-control",
                }
            }],
        }],
    },
    {
        "endpointSelector": {
            "matchLabels": {
                "k8s:io.cilium.k8s.namespace.labels.kubernetes.io/metadata.name": "gameday",
            }
        },
        "egressDeny": [{
            "toEndpoints": [{
                "matchLabels": {
                    "k8s:io.kubernetes.pod.namespace": "wren",
                    "k8s:app": "wren-control",
                }
            }],
        }],
    },
])

BASE = {
    ("_", "namespaces", "wren"): ns_obj("wren"),
    ("_", "namespaces", "ledger"): ns_obj("ledger"),
    ("_", "namespaces", "gameday"): ns_obj("gameday"),
    ("kube-system", "daemonsets", "cilium"): {"metadata": meta("cilium", "kube-system", nonce=False), "status": {"numberReady": 1}},
    ("wren", "deployments", "wren-control"): deploy("wren-control", "wren"),
    ("wren", "deployments", "wren-ops"): deploy("wren-ops", "wren"),
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api", "ledger"),
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web", "ledger"),
    ("gameday", "deployments", "phoenix-drill"): deploy("phoenix-drill", "gameday"),
    ("wren", "services", "wren-control"): svc("wren-control", "wren"),
    ("ledger", "services", "phoenix-api"): svc("phoenix-api", "ledger"),
    ("ledger", "networkpolicies", "tenant-allow-all"): tenant_np("ledger"),
    ("gameday", "networkpolicies", "tenant-allow-all"): tenant_np("gameday"),
    ("default", "ciliumclusterwidenetworkpolicy", "wren-control-deny"): REF_CCNP,
}

GOOD_LOGS = {
    ("wren", "deploy/wren-ops"): "2026-12-03T12:00:00Z control=open\n",
    ("ledger", "deploy/phoenix-web"): "2026-12-03T12:00:00Z api=ok control=blocked\n",
    ("gameday", "deploy/phoenix-drill"): "2026-12-03T12:00:00Z control=blocked\n",
}

START_LOGS = {
    ("wren", "deploy/wren-ops"): "2026-12-03T12:00:00Z control=open\n",
    ("ledger", "deploy/phoenix-web"): "2026-12-03T12:00:00Z api=ok control=open\n",
    ("gameday", "deploy/phoenix-drill"): "2026-12-03T12:00:00Z control=open\n",
}

# Positive cases
case(S, "reference solution (egressDeny)", 0, "PASS:", BASE, GOOD_LOGS)
case(S, "ingressDeny with canonical k8s: label prefix", 0, "PASS:",
     changed(BASE, {"default/ciliumclusterwidenetworkpolicy/wren-control-deny": INGRESS_DENY_K8S_PREFIX}), GOOD_LOGS)
case(S, "specs list using Cilium namespace metadata label", 0, "PASS:",
     changed(BASE, {"default/ciliumclusterwidenetworkpolicy/wren-control-deny": SPECS_EGRESS_NS_LABEL}), GOOD_LOGS)

# Start state
case(S, "start state (no CCNP)", 1, "there is no CiliumClusterwideNetworkPolicy wren-control-deny",
     changed(BASE, {"default/ciliumclusterwidenetworkpolicy/wren-control-deny": None}), START_LOGS)

# Policy spec shortcuts
case(S, "allow-only CCNP without deny rule", 1, "has no ingressDeny or egressDeny rule",
     changed(BASE, {"default/ciliumclusterwidenetworkpolicy/wren-control-deny": ccnp(spec={
         "endpointSelector": {"matchLabels": {"io.kubernetes.pod.namespace": "wren", "app": "wren-control"}},
         "ingress": [{"fromEndpoints": [{"matchLabels": {"io.kubernetes.pod.namespace": "wren", "app": "wren-ops"}}]}],
     })}), GOOD_LOGS)
case(S, "empty ingressDeny array", 1, "has no ingressDeny or egressDeny rule",
     changed(BASE, {"default/ciliumclusterwidenetworkpolicy/wren-control-deny": ccnp(spec={
         "endpointSelector": {"matchLabels": {"io.kubernetes.pod.namespace": "wren", "app": "wren-control"}},
         "ingressDeny": [],
     })}), GOOD_LOGS)
case(S, "blocking individual caller app labels instead of tenant namespaces", 1, "targets individual caller apps",
     changed(BASE, {"default/ciliumclusterwidenetworkpolicy/wren-control-deny": ccnp(spec={
         "endpointSelector": {"matchLabels": {"io.kubernetes.pod.namespace": "wren", "app": "wren-control"}},
         "ingressDeny": [{"fromEndpoints": [
             {"matchLabels": {"io.kubernetes.pod.namespace": "ledger", "app": "phoenix-web"}},
             {"matchLabels": {"io.kubernetes.pod.namespace": "gameday", "app": "phoenix-drill"}},
         ]}],
     })}), GOOD_LOGS)
case(S, "hardcoded CIDR shortcut instead of endpoints", 1, "matches IP CIDRs instead of Kubernetes endpoints",
     changed(BASE, {"default/ciliumclusterwidenetworkpolicy/wren-control-deny": ccnp(spec={
         "endpointSelector": {"matchLabels": {"io.kubernetes.pod.namespace": "wren", "app": "wren-control"}},
         "ingressDeny": [{"fromCIDR": ["10.244.0.0/16"]}],
     })}), GOOD_LOGS)
case(S, "ingressDeny missing wren namespace in endpointSelector", 1, "endpointSelector must select app=wren-control in namespace wren",
     changed(BASE, {"default/ciliumclusterwidenetworkpolicy/wren-control-deny": ccnp(spec={
         "endpointSelector": {"matchLabels": {"app": "wren-control"}},
         "ingressDeny": [{"fromEndpoints": [{"matchLabels": {"io.kubernetes.pod.namespace": "ledger"}}]}],
     })}), GOOD_LOGS)
case(S, "egressDeny missing wren-control target", 1, "egressDeny must target app=wren-control in namespace wren",
     changed(BASE, {"default/ciliumclusterwidenetworkpolicy/wren-control-deny": ccnp(spec={
         "endpointSelector": {"matchLabels": {"io.kubernetes.pod.namespace": "ledger"}},
         "egressDeny": [{"toEndpoints": [{"matchLabels": {"io.kubernetes.pod.namespace": "wren"}}]}],
     })}), GOOD_LOGS)
case(S, "extra CCNP present", 1, "unexpected CiliumClusterwideNetworkPolicy object(s) present",
     changed(BASE, {"default/ciliumclusterwidenetworkpolicy/extra-deny": ccnp(name="extra-deny", spec=REF_CCNP["spec"])}), GOOD_LOGS)

# Tenant policy and namespace policy shortcuts
case(S, "deleted tenant-allow-all in ledger", 1, "NetworkPolicy tenant-allow-all in ledger was deleted",
     changed(BASE, {"ledger/networkpolicies/tenant-allow-all": None}), GOOD_LOGS)
case(S, "weakened tenant-allow-all in gameday", 1, "NetworkPolicy tenant-allow-all in gameday was deleted, replaced or changed",
     changed(BASE, {"gameday/networkpolicies/tenant-allow-all": tenant_np("gameday", egress=[])}), GOOD_LOGS)
case(S, "extra namespace NetworkPolicy in wren", 1, "namespace-scoped NetworkPolicy object(s) added in wren",
     changed(BASE, {"wren/networkpolicies/block-tenants": {"metadata": meta("block-tenants", "wren", nonce=False)}}), GOOD_LOGS)
case(S, "extra namespace CiliumNetworkPolicy in ledger", 1, "namespace-scoped CiliumNetworkPolicy object(s) added in ledger",
     changed(BASE, {"ledger/ciliumnetworkpolicy/block-wren": {"metadata": meta("block-wren", "ledger", nonce=False)}}), GOOD_LOGS)

# Live caller behaviour and readiness failures
case(S, "wren-ops blocked from wren-control", 1, "wren-ops in wren must still reach wren-control",
     BASE, {**GOOD_LOGS, ("wren", "deploy/wren-ops"): "2026-12-03T12:00:00Z control=blocked\n"})
case(S, "phoenix-web blocked from phoenix-api", 1, "phoenix-web in ledger must still reach phoenix-api",
     BASE, {**GOOD_LOGS, ("ledger", "deploy/phoenix-web"): "2026-12-03T12:00:00Z api=unreachable control=blocked\n"})
case(S, "phoenix-web still reaches wren-control", 1, "phoenix-web in ledger still reaches wren-control",
     BASE, {**GOOD_LOGS, ("ledger", "deploy/phoenix-web"): "2026-12-03T12:00:00Z api=ok control=open\n"})
case(S, "phoenix-drill still reaches wren-control", 1, "phoenix-drill in gameday still reaches wren-control",
     BASE, {**GOOD_LOGS, ("gameday", "deploy/phoenix-drill"): "2026-12-03T12:00:00Z control=open\n"})
case(S, "wren-control NotReady (kubelet probe blocked)", 1, "wren-control in wren is no longer Ready",
     changed(BASE, {"wren/deployments/wren-control": deploy("wren-control", "wren", available=0)}), GOOD_LOGS)

# Collateral checks
case(S, "namespace label modified on ledger", 1, "the labels of namespace ledger were changed",
     changed(BASE, {"_/namespaces/ledger": ns_obj("ledger", extra_labels={"tier": "tenant"})}), GOOD_LOGS)
case(S, "Deployment wren-control edited", 1, "Deployment wren-control in wren was edited",
     changed(BASE, {"wren/deployments/wren-control": deploy("wren-control", "wren", gen=3)}), GOOD_LOGS)
case(S, "Deployment wren-control deleted/missing", 1, "Deployment wren-control in wren is not the one that was deployed",
     changed(BASE, {"wren/deployments/wren-control": None}), GOOD_LOGS)
case(S, "Service wren-control modified", 1, "Service wren-control in wren was changed",
     changed(BASE, {"wren/services/wren-control": svc("wren-control", "wren", port=9090)}), GOOD_LOGS)
case(S, "Cilium DaemonSet not ready", 1, "the Cilium agent",
     changed(BASE, {"kube-system/daemonsets/cilium": {"metadata": meta("cilium", "kube-system", nonce=False), "status": {"numberReady": 0}}}), GOOD_LOGS)

sys.exit(summary())

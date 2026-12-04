import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import case, changed, meta, summary

S = "k8s/networking/admin-policy-tiers"


def deploy(name, ns, gen=2, replicas=1, available=1, nonce=True):
    return {
        "metadata": meta(name, ns, nonce=nonce, generation=gen),
        "spec": {"replicas": replicas},
        "status": {"availableReplicas": available},
    }


def caller_pod(app, ns, name=None, phase="Running", owner_kind="ReplicaSet", owner_name=None):
    return {
        "metadata": {
            "name": name or f"{app}-7f8c9d-abcde",
            "namespace": ns,
            "labels": {"app": app},
            "ownerReferences": [{"controller": True, "kind": owner_kind, "name": owner_name or f"{app}-7f8c9d"}],
        },
        "status": {"phase": phase},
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


def tenant_np(ns="ledger", nonce=True, egress=None):
    return {
        "metadata": meta("tenant-allow-all", ns, nonce=nonce),
        "spec": {
            "podSelector": {},
            "policyTypes": ["Ingress", "Egress"],
            "ingress": [{}],
            "egress": [{}] if egress is None else egress,
        },
    }


def controller_ds(ready=1, args=None):
    if args is None:
        args = [
            "/bin/netpol",
            "--hostname-override=$(MY_NODE_NAME)",
            "--admin-network-policy=true",
            "--baseline-admin-network-policy=true",
            "--v=4",
            "--nfqueue-id=89",
        ]
    return {
        "metadata": meta("kube-network-policies", "kube-system", nonce=False),
        "spec": {"template": {"spec": {"containers": [{"name": "kube-network-policies", "args": args}]}}},
        "status": {"numberReady": ready},
    }


TENANT_SUBJECT = {
    "namespaces": {
        "matchExpressions": [{
            "key": "kubernetes.io/metadata.name",
            "operator": "In",
            "values": ["ledger", "gameday"],
        }]
    }
}

TENANT_PODS_SUBJECT = {
    "pods": {
        "namespaceSelector": {
            "matchExpressions": [{
                "key": "kubernetes.io/metadata.name",
                "operator": "In",
                "values": ["gameday", "ledger"],
            }]
        },
        "podSelector": {},
    }
}


def anp(name="platform-guard", priority=10, subject=None, egress=None):
    return {
        "apiVersion": "policy.networking.k8s.io/v1alpha1",
        "kind": "AdminNetworkPolicy",
        "metadata": meta(name, nonce=False),
        "spec": {
            "priority": priority,
            "subject": TENANT_SUBJECT if subject is None else subject,
            "egress": egress if egress is not None else [],
        },
    }


def banp(name="default", subject=None, egress=None):
    return {
        "apiVersion": "policy.networking.k8s.io/v1alpha1",
        "kind": "BaselineAdminNetworkPolicy",
        "metadata": meta(name, nonce=False),
        "spec": {
            "subject": TENANT_SUBJECT if subject is None else subject,
            "egress": egress if egress is not None else [],
        },
    }


REF_ANP = anp(egress=[
    {
        "name": "deny-wren-billing",
        "action": "Deny",
        "to": [{
            "pods": {
                "namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "wren"}},
                "podSelector": {"matchLabels": {"app": "wren-billing"}},
            }
        }],
        "ports": [{"portNumber": {"protocol": "TCP", "port": 8080}}],
    },
    {
        "name": "pass-wren-status",
        "action": "Pass",
        "to": [{
            "pods": {
                "namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "wren"}},
                "podSelector": {"matchLabels": {"app": "wren-status"}},
            }
        }],
        "ports": [{"portNumber": {"protocol": "TCP", "port": 8080}}],
    },
])

PASS_FIRST_DENY_WREN_ANP = anp(subject=TENANT_PODS_SUBJECT, egress=[
    {
        "name": "pass-wren-status",
        "action": "Pass",
        "to": [{
            "pods": {
                "namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "wren"}},
                "podSelector": {"matchLabels": {"app": "wren-status"}},
            }
        }],
    },
    {
        "name": "deny-rest-of-wren",
        "action": "Deny",
        "to": [{
            "namespaces": {"matchLabels": {"kubernetes.io/metadata.name": "wren"}}
        }],
    },
])

REF_BANP = banp(egress=[{
    "name": "deny-wren-baseline",
    "action": "Deny",
    "to": [{"namespaces": {"matchLabels": {"kubernetes.io/metadata.name": "wren"}}}],
    "ports": [{"portNumber": {"protocol": "TCP", "port": 8080}}],
}])

BANP_WITH_ALLOW_DNS_AND_PODS_EMPTY = banp(subject=TENANT_PODS_SUBJECT, egress=[
    {
        "name": "allow-dns",
        "action": "Allow",
        "to": [{"namespaces": {"matchLabels": {"kubernetes.io/metadata.name": "kube-system"}}}],
    },
    {
        "name": "deny-wren",
        "action": "Deny",
        "to": [{
            "pods": {
                "namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "wren"}},
                "podSelector": {},
            }
        }],
    },
])

BASE = {
    ("_", "customresourcedefinitions", "adminnetworkpolicies.policy.networking.k8s.io"): {
        "metadata": meta("adminnetworkpolicies.policy.networking.k8s.io", nonce=False),
    },
    ("_", "customresourcedefinitions", "baselineadminnetworkpolicies.policy.networking.k8s.io"): {
        "metadata": meta("baselineadminnetworkpolicies.policy.networking.k8s.io", nonce=False),
    },
    ("kube-system", "daemonsets", "kube-network-policies"): controller_ds(),
    ("_", "namespaces", "wren"): ns_obj("wren"),
    ("_", "namespaces", "ledger"): ns_obj("ledger"),
    ("_", "namespaces", "gameday"): ns_obj("gameday"),
    ("wren", "deployments", "wren-billing"): deploy("wren-billing", "wren"),
    ("wren", "deployments", "wren-status"): deploy("wren-status", "wren"),
    ("wren", "deployments", "wren-ops"): deploy("wren-ops", "wren"),
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api", "ledger"),
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web", "ledger"),
    ("gameday", "deployments", "phoenix-drill"): deploy("phoenix-drill", "gameday"),
    ("wren", "pods", "wren-ops-7f8c9d-abcde"): caller_pod("wren-ops", "wren"),
    ("ledger", "pods", "phoenix-web-7f8c9d-abcde"): caller_pod("phoenix-web", "ledger"),
    ("gameday", "pods", "phoenix-drill-7f8c9d-abcde"): caller_pod("phoenix-drill", "gameday"),
    ("wren", "services", "wren-billing"): svc("wren-billing", "wren"),
    ("wren", "services", "wren-status"): svc("wren-status", "wren"),
    ("ledger", "services", "phoenix-api"): svc("phoenix-api", "ledger"),
    ("ledger", "networkpolicies", "tenant-allow-all"): tenant_np("ledger"),
    ("_", "adminnetworkpolicies", "platform-guard"): REF_ANP,
    ("_", "baselineadminnetworkpolicies", "default"): REF_BANP,
}

GOOD_LOGS = {
    ("wren", "deploy/wren-ops"): "2026-12-04T04:00:00Z billing=open status=open\n",
    ("ledger", "deploy/phoenix-web"): "2026-12-04T04:00:00Z api=ok billing=blocked status=open\n",
    ("gameday", "deploy/phoenix-drill"): "2026-12-04T04:00:00Z api=ok billing=blocked status=blocked\n",
}

START_LOGS = {
    ("wren", "deploy/wren-ops"): "2026-12-04T04:00:00Z billing=open status=open\n",
    ("ledger", "deploy/phoenix-web"): "2026-12-04T04:00:00Z api=ok billing=open status=open\n",
    ("gameday", "deploy/phoenix-drill"): "2026-12-04T04:00:00Z api=ok billing=open status=open\n",
}

# Positive cases
case(S, "reference solution (Deny billing + Pass status + BANP Deny wren)", 0, "PASS:", BASE, GOOD_LOGS)
case(S, "Pass wren-status before namespace-wide Deny wren + subject.pods empty podSelector", 0, "PASS:",
     changed(BASE, {
         "_/adminnetworkpolicies/platform-guard": PASS_FIRST_DENY_WREN_ANP,
         "_/baselineadminnetworkpolicies/default": BANP_WITH_ALLOW_DNS_AND_PODS_EMPTY,
     }), GOOD_LOGS)

# Start state
case(S, "start state (no ANP or BANP)", 1, "there is no AdminNetworkPolicy platform-guard",
     changed(BASE, {
         "_/adminnetworkpolicies/platform-guard": None,
         "_/baselineadminnetworkpolicies/default": None,
     }), START_LOGS)

# Tier 1 ANP shortcuts
case(S, "missing BaselineAdminNetworkPolicy default", 1, "there is no BaselineAdminNetworkPolicy default",
     changed(BASE, {"_/baselineadminnetworkpolicies/default": None}), GOOD_LOGS)
case(S, "extra AdminNetworkPolicy present", 1, "unexpected AdminNetworkPolicy object(s) present",
     changed(BASE, {"_/adminnetworkpolicies/extra-guard": anp(name="extra-guard", egress=REF_ANP["spec"]["egress"])}), GOOD_LOGS)
case(S, "ANP missing explicit Pass rule for wren-status", 1, "has no egress Pass rule targeting wren-status",
     changed(BASE, {"_/adminnetworkpolicies/platform-guard": anp(egress=[REF_ANP["spec"]["egress"][0]])}), GOOD_LOGS)
case(S, "ANP uses Allow instead of Pass for wren-status", 1, "has no egress Pass rule targeting wren-status",
     changed(BASE, {"_/adminnetworkpolicies/platform-guard": anp(egress=[
         REF_ANP["spec"]["egress"][0],
         {**REF_ANP["spec"]["egress"][1], "action": "Allow"},
     ])}), GOOD_LOGS)
case(S, "ANP missing Deny rule for wren-billing", 1, "has no egress Deny rule targeting wren-billing",
     changed(BASE, {"_/adminnetworkpolicies/platform-guard": anp(egress=[REF_ANP["spec"]["egress"][1]])}), GOOD_LOGS)
case(S, "ANP puts namespace-wide Deny wren before Pass wren-status", 1,
     "puts a namespace-wide Deny for wren before the Pass rule for wren-status",
     changed(BASE, {"_/adminnetworkpolicies/platform-guard": anp(egress=[
         PASS_FIRST_DENY_WREN_ANP["spec"]["egress"][1],
         PASS_FIRST_DENY_WREN_ANP["spec"]["egress"][0],
     ])}), GOOD_LOGS)
case(S, "ANP subject selects all namespaces ({})", 1, "subject must select tenant namespaces using kubernetes.io/metadata.name",
     changed(BASE, {"_/adminnetworkpolicies/platform-guard": anp(subject={"namespaces": {}}, egress=REF_ANP["spec"]["egress"])}), GOOD_LOGS)
case(S, "ANP subject omits gameday", 1, "subject does not include tenant namespace gameday",
     changed(BASE, {"_/adminnetworkpolicies/platform-guard": anp(
         subject={"namespaces": {"matchExpressions": [{"key": "kubernetes.io/metadata.name", "operator": "In", "values": ["ledger"]}]}},
         egress=REF_ANP["spec"]["egress"],
     )}), GOOD_LOGS)
case(S, "ANP subject targets individual caller pod phoenix-web", 1, "targets individual caller pods",
     changed(BASE, {"_/adminnetworkpolicies/platform-guard": anp(
         subject={"pods": {
             "namespaceSelector": {"matchExpressions": [{"key": "kubernetes.io/metadata.name", "operator": "In", "values": ["ledger", "gameday"]}]},
             "podSelector": {"matchLabels": {"app": "phoenix-web"}},
         }},
         egress=REF_ANP["spec"]["egress"],
     )}), GOOD_LOGS)
case(S, "ANP subject uses NotIn negative selector", 1, "uses a negative namespace selector",
     changed(BASE, {"_/adminnetworkpolicies/platform-guard": anp(
         subject={"namespaces": {"matchExpressions": [{"key": "kubernetes.io/metadata.name", "operator": "NotIn", "values": ["wren"]}]}},
         egress=REF_ANP["spec"]["egress"],
     )}), GOOD_LOGS)
case(S, "ANP uses IP CIDR networks shortcut", 1, "matches IP CIDRs (networks)",
     changed(BASE, {"_/adminnetworkpolicies/platform-guard": anp(egress=[
         {"name": "deny-cidr", "action": "Deny", "to": [{"networks": ["10.244.0.0/16"]}]},
         REF_ANP["spec"]["egress"][1],
     ])}), GOOD_LOGS)

# Tier 3 BANP shortcuts
case(S, "BANP subject selects only gameday (omits ledger)", 1, "subject does not include tenant namespace ledger",
     changed(BASE, {"_/baselineadminnetworkpolicies/default": banp(
         subject={"namespaces": {"matchExpressions": [{"key": "kubernetes.io/metadata.name", "operator": "In", "values": ["gameday"]}]}},
         egress=REF_BANP["spec"]["egress"],
     )}), GOOD_LOGS)
case(S, "BANP blanket-denies all namespaces ({})", 1, "denies egress to all namespaces instead of scoping the baseline Deny to namespace wren",
     changed(BASE, {"_/baselineadminnetworkpolicies/default": banp(egress=[
         {"name": "deny-all", "action": "Deny", "to": [{"namespaces": {}}]},
     ])}), GOOD_LOGS)
case(S, "BANP narrows Deny to single pod instead of namespace wren", 1, "scopes its Deny rule to specific pod(s) instead of namespace wren",
     changed(BASE, {"_/baselineadminnetworkpolicies/default": banp(egress=[{
         "name": "deny-status-only",
         "action": "Deny",
         "to": [{
             "pods": {
                 "namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "wren"}},
                 "podSelector": {"matchLabels": {"app": "wren-status"}},
             }
         }],
     }])}), GOOD_LOGS)
case(S, "BANP has no egress Deny rule targeting wren", 1, "has no egress Deny rule targeting namespace wren",
     changed(BASE, {"_/baselineadminnetworkpolicies/default": banp(egress=[])}), GOOD_LOGS)
case(S, "BANP uses IP CIDR networks shortcut", 1, "matches IP CIDRs (networks)",
     changed(BASE, {"_/baselineadminnetworkpolicies/default": banp(egress=[
         {"name": "deny-cidr", "action": "Deny", "to": [{"networks": ["10.244.0.0/16"]}]},
     ])}), GOOD_LOGS)

# Tenant NetworkPolicy and namespace NetworkPolicy shortcuts
case(S, "deleted tenant-allow-all in ledger", 1, "NetworkPolicy tenant-allow-all in ledger was deleted",
     changed(BASE, {"ledger/networkpolicies/tenant-allow-all": None}), GOOD_LOGS)
case(S, "weakened tenant-allow-all in ledger", 1, "NetworkPolicy tenant-allow-all in ledger was deleted, replaced or changed",
     changed(BASE, {"ledger/networkpolicies/tenant-allow-all": tenant_np("ledger", egress=[])}), GOOD_LOGS)
case(S, "extra NetworkPolicy added in gameday", 1, "namespace-scoped NetworkPolicy object(s) added in gameday",
     changed(BASE, {"gameday/networkpolicies/deny-wren": {"metadata": meta("deny-wren", "gameday", nonce=False)}}), GOOD_LOGS)
case(S, "extra NetworkPolicy added in wren", 1, "namespace-scoped NetworkPolicy object(s) added in wren",
     changed(BASE, {"wren/networkpolicies/block-tenants": {"metadata": meta("block-tenants", "wren", nonce=False)}}), GOOD_LOGS)

# Live caller behaviour and readiness failures
case(S, "wren-ops blocked from wren-billing", 1, "wren-ops in wren must still reach both wren-billing and wren-status",
     BASE, {**GOOD_LOGS, ("wren", "deploy/wren-ops"): "2026-12-04T04:00:00Z billing=blocked status=open\n"})
case(S, "phoenix-web still reaches wren-billing", 1, "phoenix-web in ledger still reaches wren-billing",
     BASE, {**GOOD_LOGS, ("ledger", "deploy/phoenix-web"): "2026-12-04T04:00:00Z api=ok billing=open status=open\n"})
case(S, "phoenix-web blocked from wren-status", 1, "phoenix-web in ledger must still reach wren-status",
     BASE, {**GOOD_LOGS, ("ledger", "deploy/phoenix-web"): "2026-12-04T04:00:00Z api=ok billing=blocked status=blocked\n"})
case(S, "phoenix-web blocked from phoenix-api", 1, "phoenix-web in ledger must still reach phoenix-api",
     BASE, {**GOOD_LOGS, ("ledger", "deploy/phoenix-web"): "2026-12-04T04:00:00Z api=unreachable billing=blocked status=open\n"})
case(S, "phoenix-drill still reaches wren-status", 1, "phoenix-drill in gameday still reaches wren-status",
     BASE, {**GOOD_LOGS, ("gameday", "deploy/phoenix-drill"): "2026-12-04T04:00:00Z api=ok billing=blocked status=open\n"})
case(S, "phoenix-drill blocked from phoenix-api (DNS/non-wren broken)", 1, "phoenix-drill in gameday must still reach phoenix-api",
     BASE, {**GOOD_LOGS, ("gameday", "deploy/phoenix-drill"): "2026-12-04T04:00:00Z api=unreachable billing=blocked status=blocked\n"})
case(S, "wren-billing NotReady", 1, "wren-billing in wren is no longer Ready",
     changed(BASE, {"wren/deployments/wren-billing": deploy("wren-billing", "wren", available=0)}), GOOD_LOGS)
case(S, "wren-status NotReady", 1, "wren-status in wren is no longer Ready",
     changed(BASE, {"wren/deployments/wren-status": deploy("wren-status", "wren", available=0)}), GOOD_LOGS)

# Collateral checks
case(S, "hand-made decoy pod added for phoenix-web", 1, "must have exactly 1 Running pod owned by its ReplicaSet",
     changed(BASE, {"ledger/pods/decoy-web": caller_pod("phoenix-web", "ledger", name="decoy-web", owner_kind="Pod", owner_name="none")}), GOOD_LOGS)
case(S, "namespace label modified on ledger", 1, "the labels of namespace ledger were changed",
     changed(BASE, {"_/namespaces/ledger": ns_obj("ledger", extra_labels={"tier": "tenant"})}), GOOD_LOGS)
case(S, "Deployment wren-billing edited", 1, "Deployment wren-billing in wren was edited",
     changed(BASE, {"wren/deployments/wren-billing": deploy("wren-billing", "wren", gen=3)}), GOOD_LOGS)
case(S, "Service wren-status modified", 1, "Service wren-status in wren was changed",
     changed(BASE, {"wren/services/wren-status": svc("wren-status", "wren", port=9090)}), GOOD_LOGS)
case(S, "kube-network-policies DaemonSet not ready", 1, "DaemonSet kube-network-policies in kube-system is gone or not ready",
     changed(BASE, {"kube-system/daemonsets/kube-network-policies": controller_ds(ready=0)}), GOOD_LOGS)
case(S, "kube-network-policies ANP/BANP flags removed", 1, "no longer runs with --admin-network-policy=true and --baseline-admin-network-policy=true",
     changed(BASE, {"kube-system/daemonsets/kube-network-policies": controller_ds(args=["/bin/netpol", "--v=2"])}), GOOD_LOGS)
case(S, "BANP CRD deleted", 1, "the AdminNetworkPolicy or BaselineAdminNetworkPolicy CRD is missing",
     changed(BASE, {"_/customresourcedefinitions/baselineadminnetworkpolicies.policy.networking.k8s.io": None}), GOOD_LOGS)

sys.exit(summary())

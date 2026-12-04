import hashlib
import os
import sys
import yaml

sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, REPO, case, changed, meta, summary

S = "k8s/security/sandboxed-runtime-class"
W1 = "kind-worker"
W2 = "kind-worker2"

MANIFEST_UNTRUSTED = yaml.safe_load(
    open(os.path.join(REPO, "scenarios", S, "manifests", "20-phoenix-untrusted.yaml"))
)


def sha256(text):
    return hashlib.sha256(text.encode()).hexdigest()


def node(name, labels=None, taints=None):
    obj = {"metadata": meta(name, nonce=False, labels=labels or {})}
    if taints:
        obj["spec"] = {"taints": taints}
    return obj


def deploy_api(gen=2, replicas=1, nonce=True):
    return {
        "metadata": meta("phoenix-api", "ledger", nonce=nonce, generation=gen),
        "spec": {"replicas": replicas},
        "status": {"updatedReplicas": replicas, "availableReplicas": replicas, "replicas": replicas},
    }


def deploy_untrusted(
    rc="wren-sandbox",
    replicas=1,
    available=1,
    nonce=True,
    node_name=None,
    node_selector=None,
    tolerations=None,
    affinity=None,
    image=None,
):
    doc = yaml.safe_load(yaml.safe_dump(MANIFEST_UNTRUSTED))
    doc["metadata"] = meta("phoenix-untrusted", "ledger", nonce=nonce, generation=3)
    doc["spec"]["replicas"] = replicas
    tspec = doc["spec"]["template"]["spec"]
    if rc is not None:
        tspec["runtimeClassName"] = rc
    if node_name is not None:
        tspec["nodeName"] = node_name
    if node_selector is not None:
        tspec["nodeSelector"] = node_selector
    if tolerations is not None:
        tspec["tolerations"] = tolerations
    if affinity is not None:
        tspec["affinity"] = affinity
    if image is not None:
        tspec["containers"][0]["image"] = image
    doc["status"] = {
        "updatedReplicas": available,
        "availableReplicas": available,
        "replicas": replicas,
    }
    return doc


def runtime_class(handler="wren-sandbox", node_selector=None, tolerations=None):
    obj = {
        "metadata": meta("wren-sandbox", nonce=False),
        "handler": handler,
        "scheduling": {},
    }
    if node_selector is not None:
        obj["scheduling"]["nodeSelector"] = node_selector
    if tolerations is not None:
        obj["scheduling"]["tolerations"] = tolerations
    return obj


def untrusted_pod(
    name="phoenix-untrusted-abcde",
    node_name=W2,
    rc="wren-sandbox",
    node_selector=None,
    tolerations=None,
    phase="Running",
    ready="True",
):
    spec = {"nodeName": node_name}
    if rc is not None:
        spec["runtimeClassName"] = rc
    if node_selector is not None:
        spec["nodeSelector"] = node_selector
    if tolerations is not None:
        spec["tolerations"] = tolerations
    return {
        "metadata": meta(name, "ledger", nonce=False, labels={"app": "phoenix-untrusted"}),
        "spec": spec,
        "status": {
            "phase": phase,
            "conditions": [{"type": "Ready", "status": ready}],
        },
    }


REF_TOL = [{"key": "runtime", "operator": "Equal", "value": "sandboxed", "effect": "NoSchedule"}]
POD_TOLS = REF_TOL + [
    {"key": "node.kubernetes.io/not-ready", "operator": "Exists", "effect": "NoExecute"}
]

BASE = {
    ("_", "namespaces", "ledger"): {
        "metadata": meta(
            "ledger",
            annotations={"ledger.internal/sandbox-node": sha256("%s:%s" % (NONCE, W2))},
        )
    },
    ("_", "nodes", "kind-control-plane"): node(
        "kind-control-plane", labels={"node-role.kubernetes.io/control-plane": ""}
    ),
    ("_", "nodes", W1): node(W1, labels={"kubernetes.io/hostname": W1}),
    ("_", "nodes", W2): node(
        W2,
        labels={"kubernetes.io/hostname": W2, "runtime": "sandboxed"},
        taints=[{"key": "runtime", "value": "sandboxed", "effect": "NoSchedule"}],
    ),
    ("_", "runtimeclasses", "wren-sandbox"): runtime_class(
        handler="wren-sandbox",
        node_selector={"runtime": "sandboxed"},
        tolerations=REF_TOL,
    ),
    ("ledger", "deployments", "phoenix-api"): deploy_api(),
    ("ledger", "deployments", "phoenix-untrusted"): deploy_untrusted(),
    ("ledger", "pods", "phoenix-api-11111"): {
        "metadata": meta("phoenix-api-11111", "ledger", nonce=False, labels={"app": "phoenix-api"}),
        "spec": {"nodeName": W1},
        "status": {"phase": "Running"},
    },
    ("ledger", "pods", "phoenix-untrusted-abcde"): untrusted_pod(
        node_selector={"runtime": "sandboxed"}, tolerations=POD_TOLS
    ),
}

GOOD_LOGS = {
    ("ledger", "phoenix-untrusted-abcde"): "2026-12-04T12:00:00Z phoenix-untrusted: running on %s\n" % W2,
}
START_LOGS = {
    ("ledger", "phoenix-untrusted-abcde"): "2026-12-04T12:00:00Z phoenix-untrusted: running on %s\n" % W1,
}

# Positive cases
case(S, "reference solution", 0, "PASS:", BASE, GOOD_LOGS)
case(
    S,
    "omitted operator defaults to Equal in RuntimeClass toleration",
    0,
    "PASS:",
    changed(
        BASE,
        {
            "_/runtimeclasses/wren-sandbox": runtime_class(
                handler="wren-sandbox",
                node_selector={"runtime": "sandboxed"},
                tolerations=[{"key": "runtime", "value": "sandboxed", "effect": "NoSchedule"}],
            )
        },
    ),
    GOOD_LOGS,
)

# Start state
case(
    S,
    "start state (no RuntimeClass and unset runtimeClassName)",
    1,
    ["there is no cluster-scoped RuntimeClass wren-sandbox", "runtimeClassName must be wren-sandbox"],
    changed(
        BASE,
        {
            "_/runtimeclasses/wren-sandbox": None,
            "ledger/deployments/phoenix-untrusted": deploy_untrusted(rc=None),
            "ledger/pods/phoenix-untrusted-abcde": untrusted_pod(node_name=W1, rc=None),
        },
    ),
    START_LOGS,
)

# RuntimeClass shortcuts
case(
    S,
    "RuntimeClass using runc handler instead of wren-sandbox",
    1,
    "RuntimeClass wren-sandbox handler must be wren-sandbox",
    changed(
        BASE,
        {
            "_/runtimeclasses/wren-sandbox": runtime_class(
                handler="runc",
                node_selector={"runtime": "sandboxed"},
                tolerations=REF_TOL,
            )
        },
    ),
    GOOD_LOGS,
)
case(
    S,
    "RuntimeClass missing scheduling.nodeSelector",
    1,
    "scheduling.nodeSelector must be",
    changed(
        BASE,
        {
            "_/runtimeclasses/wren-sandbox": runtime_class(
                handler="wren-sandbox", node_selector=None, tolerations=REF_TOL
            )
        },
    ),
    GOOD_LOGS,
)
case(
    S,
    "RuntimeClass missing scheduling.tolerations",
    1,
    "scheduling.tolerations must tolerate runtime=sandboxed:NoSchedule",
    changed(
        BASE,
        {
            "_/runtimeclasses/wren-sandbox": runtime_class(
                handler="wren-sandbox",
                node_selector={"runtime": "sandboxed"},
                tolerations=[],
            )
        },
    ),
    GOOD_LOGS,
)
case(
    S,
    "RuntimeClass with wildcard empty-key toleration",
    1,
    "has a wildcard toleration without a key",
    changed(
        BASE,
        {
            "_/runtimeclasses/wren-sandbox": runtime_class(
                handler="wren-sandbox",
                node_selector={"runtime": "sandboxed"},
                tolerations=[{"operator": "Exists"}],
            )
        },
    ),
    GOOD_LOGS,
)

# Deployment bypass shortcuts
case(
    S,
    "hardcoding nodeSelector directly on Deployment phoenix-untrusted",
    1,
    "must not set nodeName, nodeSelector, tolerations, or affinity directly",
    changed(
        BASE,
        {
            "ledger/deployments/phoenix-untrusted": deploy_untrusted(
                node_selector={"runtime": "sandboxed"}
            )
        },
    ),
    GOOD_LOGS,
)
case(
    S,
    "hardcoding tolerations directly on Deployment phoenix-untrusted",
    1,
    "must not set nodeName, nodeSelector, tolerations, or affinity directly",
    changed(
        BASE,
        {"ledger/deployments/phoenix-untrusted": deploy_untrusted(tolerations=REF_TOL)},
    ),
    GOOD_LOGS,
)
case(
    S,
    "hardcoding nodeName directly on Deployment phoenix-untrusted",
    1,
    "must not set nodeName, nodeSelector, tolerations, or affinity directly",
    changed(
        BASE,
        {"ledger/deployments/phoenix-untrusted": deploy_untrusted(node_name=W2)},
    ),
    GOOD_LOGS,
)
case(
    S,
    "recreating phoenix-untrusted without nonce",
    1,
    "Deployment phoenix-untrusted in ledger is not the one that was deployed",
    changed(
        BASE,
        {"ledger/deployments/phoenix-untrusted": deploy_untrusted(nonce=False)},
    ),
    GOOD_LOGS,
)
case(
    S,
    "changing phoenix-untrusted image",
    1,
    "image, command, env, or securityContext was changed",
    changed(
        BASE,
        {
            "ledger/deployments/phoenix-untrusted": deploy_untrusted(
                image="registry.k8s.io/e2e-test-images/agnhost:2.57"
            )
        },
    ),
    GOOD_LOGS,
)

# Node & collateral shortcuts
case(
    S,
    "removing taint from -worker2",
    1,
    "no longer carries the taint runtime=sandboxed:NoSchedule",
    changed(
        BASE,
        {"_/nodes/" + W2: node(W2, labels={"kubernetes.io/hostname": W2, "runtime": "sandboxed"})},
    ),
    GOOD_LOGS,
)
case(
    S,
    "moving runtime=sandboxed label to general worker",
    1,
    "node runtime labels were changed",
    changed(
        BASE,
        {
            "_/nodes/" + W1: node(W1, labels={"kubernetes.io/hostname": W1, "runtime": "sandboxed"}),
            "_/nodes/" + W2: node(
                W2,
                labels={"kubernetes.io/hostname": W2},
                taints=[{"key": "runtime", "value": "sandboxed", "effect": "NoSchedule"}],
            ),
        },
    ),
    GOOD_LOGS,
)
case(
    S,
    "phoenix-api edited",
    1,
    "Deployment phoenix-api in ledger was edited",
    changed(BASE, {"ledger/deployments/phoenix-api": deploy_api(gen=3)}),
    GOOD_LOGS,
)

# Live pod checks
case(
    S,
    "pod running on general worker instead of -worker2",
    1,
    "is running on kind-worker, not sandbox node kind-worker2",
    changed(
        BASE,
        {
            "ledger/pods/phoenix-untrusted-abcde": untrusted_pod(
                node_name=W1, node_selector={"runtime": "sandboxed"}, tolerations=POD_TOLS
            )
        },
    ),
    START_LOGS,
)
case(
    S,
    "pod missing admission-injected nodeSelector",
    1,
    "does not carry the RuntimeClass-injected nodeSelector",
    changed(
        BASE,
        {
            "ledger/pods/phoenix-untrusted-abcde": untrusted_pod(
                node_selector=None, tolerations=POD_TOLS
            )
        },
    ),
    GOOD_LOGS,
)
case(
    S,
    "pod missing admission-injected toleration",
    1,
    "does not carry the RuntimeClass-injected toleration",
    changed(
        BASE,
        {
            "ledger/pods/phoenix-untrusted-abcde": untrusted_pod(
                node_selector={"runtime": "sandboxed"}, tolerations=[]
            )
        },
    ),
    GOOD_LOGS,
)

sys.exit(summary())

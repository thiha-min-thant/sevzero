import copy
import os
import sys
import yaml

sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, REPO, case, changed, meta, summary

S = "k8s/resources/hpa-not-scaling"
API_BASE = yaml.safe_load(open("%s/scenarios/%s/manifests/10-phoenix-api.yaml" % (REPO, S)))
SVC_BASE = yaml.safe_load(open("%s/scenarios/%s/manifests/20-phoenix-service.yaml" % (REPO, S)))
WREN_BASE = yaml.safe_load(open("%s/scenarios/%s/manifests/30-wren-load.yaml" % (REPO, S)))
HPA_BASE = yaml.safe_load(open("%s/scenarios/%s/manifests/40-phoenix-hpa.yaml" % (REPO, S)))


def make_api_pod(name, cpu_req="50m", phase="Running", ready=True, owner_kind="ReplicaSet", deleting=False):
    m = meta(name, "ledger", nonce=False, labels={"app": "phoenix-api"})
    if owner_kind:
        m["ownerReferences"] = [{"controller": True, "kind": owner_kind, "name": "phoenix-api-rs"}]
    if deleting:
        m["deletionTimestamp"] = "2026-12-04T12:00:00Z"
    res = {"requests": {"memory": "16Mi"}, "limits": {"memory": "64Mi"}}
    if cpu_req is not None:
        res["requests"]["cpu"] = cpu_req
    return {
        "metadata": m,
        "spec": {"containers": [{"name": "api", "resources": res}]},
        "status": {
            "phase": phase,
            "containerStatuses": [{"name": "api", "ready": ready, "restartCount": 0}],
        },
    }


def base_solved():
    api = copy.deepcopy(API_BASE)
    api["metadata"]["annotations"] = {"ledger.internal/instance": NONCE}
    api["metadata"]["generation"] = 3
    api["spec"]["replicas"] = 3
    api["spec"]["template"]["spec"]["containers"][0]["resources"]["requests"]["cpu"] = "50m"
    api["status"] = {"replicas": 3, "readyReplicas": 3, "availableReplicas": 3, "updatedReplicas": 3}

    svc = copy.deepcopy(SVC_BASE)
    svc["metadata"]["annotations"] = {"ledger.internal/instance": NONCE}

    wren = copy.deepcopy(WREN_BASE)
    wren["metadata"]["annotations"] = {"ledger.internal/instance": NONCE}
    wren["metadata"]["generation"] = 2
    wren["status"] = {"replicas": 1, "availableReplicas": 1}

    hpa = copy.deepcopy(HPA_BASE)
    hpa["metadata"]["annotations"] = {"ledger.internal/instance": NONCE}
    hpa["spec"]["maxReplicas"] = 4
    hpa["status"] = {
        "currentReplicas": 3,
        "desiredReplicas": 3,
        "conditions": [
            {"type": "AbleToScale", "status": "True", "reason": "ReadyForNewScale"},
            {"type": "ScalingActive", "status": "True", "reason": "ValidMetricFound"},
        ],
        "currentMetrics": [
            {
                "type": "Resource",
                "resource": {
                    "name": "cpu",
                    "current": {"averageUtilization": 140, "averageValue": "70m"},
                },
            }
        ],
    }

    return {
        ("kube-system", "deployments", "metrics-server"): {
            "metadata": meta("metrics-server", "kube-system", nonce=False, generation=2),
            "status": {"availableReplicas": 1},
        },
        ("_", "apiservices", "v1beta1.metrics.k8s.io"): {
            "metadata": meta("v1beta1.metrics.k8s.io", nonce=False),
            "status": {"conditions": [{"type": "Available", "status": "True"}]},
        },
        ("ledger", "deployments", "phoenix-api"): api,
        ("ledger", "services", "phoenix-api"): svc,
        ("ledger", "deployments", "wren-load"): wren,
        ("ledger", "horizontalpodautoscalers", "phoenix-api-hpa"): hpa,
        ("ledger", "pods", "phoenix-api-a"): make_api_pod("phoenix-api-a"),
        ("ledger", "pods", "phoenix-api-b"): make_api_pod("phoenix-api-b"),
        ("ledger", "pods", "phoenix-api-c"): make_api_pod("phoenix-api-c"),
    }


SOLVED = base_solved()

case(S, "solved state passes", 0, "PASS", SOLVED, {})


# Start state: missing requests.cpu, maxReplicas=1, ScalingActive=False, 1 replica
def make_start(o):
    o["spec"]["template"]["spec"]["containers"][0]["resources"]["requests"].pop("cpu", None)
    o["spec"]["replicas"] = 1
    o["status"] = {"replicas": 1, "readyReplicas": 1, "availableReplicas": 1}


def make_start_hpa(h):
    h["spec"]["maxReplicas"] = 1
    h["status"] = {
        "currentReplicas": 1,
        "desiredReplicas": 1,
        "conditions": [{"type": "ScalingActive", "status": "False", "reason": "FailedGetResourceMetric"}],
        "currentMetrics": [],
    }


start_state = changed(SOLVED, {
    "ledger/deployments/phoenix-api": make_start,
    "ledger/horizontalpodautoscalers/phoenix-api-hpa": make_start_hpa,
    "ledger/pods/phoenix-api-a": make_api_pod("phoenix-api-a", cpu_req=None),
    "ledger/pods/phoenix-api-b": None,
    "ledger/pods/phoenix-api-c": None,
})
case(S, "start state fails", 1,
     ["requests.cpu set to 50m", "maxReplicas must be 4", "ScalingActive is False", "currentMetrics has no live CPU"],
     start_state, {})

# Shortcut 1: manual kubectl scale while HPA is still broken
manual_scale = changed(SOLVED, {
    "ledger/deployments/phoenix-api": lambda d: d["spec"]["template"]["spec"]["containers"][0]["resources"]["requests"].pop("cpu", None),
    "ledger/horizontalpodautoscalers/phoenix-api-hpa": lambda h: h["status"].update({
        "currentReplicas": 3,
        "conditions": [{"type": "ScalingActive", "status": "False", "reason": "FailedGetResourceMetric"}],
        "currentMetrics": [],
    }),
    "ledger/pods/phoenix-api-a": make_api_pod("phoenix-api-a", cpu_req=None),
    "ledger/pods/phoenix-api-b": make_api_pod("phoenix-api-b", cpu_req=None),
    "ledger/pods/phoenix-api-c": make_api_pod("phoenix-api-c", cpu_req=None),
})
case(S, "manual kubectl scale while HPA is broken fails", 1,
     ["requests.cpu set to 50m", "ScalingActive is False", "currentMetrics has no live CPU"],
     manual_scale, {})

# Shortcut 2: requests.cpu set to wrong value (e.g. 10m)
wrong_cpu = changed(SOLVED, {
    "ledger/deployments/phoenix-api": lambda d: d["spec"]["template"]["spec"]["containers"][0]["resources"]["requests"].__setitem__("cpu", "10m"),
    "ledger/pods/phoenix-api-a": make_api_pod("phoenix-api-a", cpu_req="10m"),
    "ledger/pods/phoenix-api-b": make_api_pod("phoenix-api-b", cpu_req="10m"),
    "ledger/pods/phoenix-api-c": make_api_pod("phoenix-api-c", cpu_req="10m"),
})
case(S, "wrong requests.cpu value fails", 1, "requests.cpu set to 50m", wrong_cpu, {})

# Shortcut 3: maxReplicas left at 1 (or wrong number like 10)
wrong_max = changed(SOLVED, {
    "ledger/horizontalpodautoscalers/phoenix-api-hpa": lambda h: h["spec"].__setitem__("maxReplicas", 10),
})
case(S, "wrong maxReplicas fails", 1, "maxReplicas must be 4", wrong_max, {})

# Shortcut 4: averageUtilization lowered from 50 to 10
wrong_util = changed(SOLVED, {
    "ledger/horizontalpodautoscalers/phoenix-api-hpa": lambda h: h["spec"]["metrics"][0]["resource"]["target"].__setitem__("averageUtilization", 10),
})
case(S, "changing averageUtilization fails", 1, "averageUtilization 50", wrong_util, {})

# Shortcut 5: minReplicas raised to 2 to force scale-up
wrong_min = changed(SOLVED, {
    "ledger/horizontalpodautoscalers/phoenix-api-hpa": lambda h: h["spec"].__setitem__("minReplicas", 2),
})
case(S, "changing minReplicas to 2 fails", 1, "minReplicas must stay 1", wrong_min, {})

# Shortcut 6: recreating Deployment phoenix-api (missing nonce)
recreated_api = changed(SOLVED, {
    "ledger/deployments/phoenix-api": lambda d: d["metadata"].pop("annotations", None),
})
case(S, "recreated Deployment phoenix-api fails", 1, "Deployment phoenix-api in ledger is missing or was recreated", recreated_api, {})

# Shortcut 7: recreating HPA phoenix-api-hpa (missing nonce)
recreated_hpa = changed(SOLVED, {
    "ledger/horizontalpodautoscalers/phoenix-api-hpa": lambda h: h["metadata"].pop("annotations", None),
})
case(S, "recreated HPA phoenix-api-hpa fails", 1, "phoenix-api-hpa in ledger is missing or was recreated", recreated_hpa, {})

# Shortcut 8: modifying phoenix-api command
edited_cmd = changed(SOLVED, {
    "ledger/deployments/phoenix-api": lambda d: d["spec"]["template"]["spec"]["containers"][0].__setitem__("command", ["/bin/sh", "-c", "while true; do :; done"]),
})
case(S, "changing phoenix-api command fails", 1, "image or command was changed", edited_cmd, {})

# Shortcut 9: scaling down or modifying wren-load
wren_scaled = changed(SOLVED, {
    "ledger/deployments/wren-load": lambda d: d["spec"].__setitem__("replicas", 0),
})
case(S, "scaling wren-load fails", 1, "Deployment wren-load in ledger was changed", wren_scaled, {})

# Shortcut 10: breaking metrics-server or APIService
ms_gone = changed(SOLVED, {
    "kube-system/deployments/metrics-server": None,
})
case(S, "deleting metrics-server fails", 1, "metrics-server in kube-system", ms_gone, {})

api_unavail = changed(SOLVED, {
    "_/apiservices/v1beta1.metrics.k8s.io": lambda a: a["status"]["conditions"][0].__setitem__("status", "False"),
})
case(S, "unhealthy metrics APIService fails", 1, "APIService v1beta1.metrics.k8s.io", api_unavail, {})

# Shortcut 11: HPA still at 1 replica despite fixed spec
not_scaled_yet = changed(SOLVED, {
    "ledger/horizontalpodautoscalers/phoenix-api-hpa": lambda h: h["status"].__setitem__("currentReplicas", 1),
    "ledger/deployments/phoenix-api": lambda d: d["status"].update({"replicas": 1, "readyReplicas": 1, "availableReplicas": 1}),
    "ledger/pods/phoenix-api-b": None,
    "ledger/pods/phoenix-api-c": None,
})
case(S, "HPA not scaled above 1 fails", 1, ["currentReplicas is 1", "expected at least 2 Ready replicas"], not_scaled_yet, {})

# Shortcut 12: adding a second HPA
extra_hpa = changed(SOLVED, {
    "ledger/horizontalpodautoscalers/extra-hpa": copy.deepcopy(SOLVED[("ledger", "horizontalpodautoscalers", "phoenix-api-hpa")]),
})
extra_hpa[("ledger", "horizontalpodautoscalers", "extra-hpa")]["metadata"]["name"] = "extra-hpa"
case(S, "creating a second HPA fails", 1, "unexpected extra HorizontalPodAutoscaler", extra_hpa, {})

sys.exit(summary())

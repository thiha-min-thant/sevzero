import copy
import hashlib
import os
import sys
import yaml

sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, REPO, case, changed, meta, summary

S = "k8s/observability/top-memory-consumer"
CACHES = list(yaml.safe_load_all(open("%s/scenarios/%s/manifests/10-phoenix-caches.yaml" % (REPO, S))))


def mark(val):
    return hashlib.sha256(("%s:%s" % (NONCE, val)).encode()).hexdigest()[:16]


UIDS = {
    "ns-ledger": "uid-ns-ledger",
    "ms-deploy": "uid-ms-deploy",
    "ms-api": "uid-ms-api",
    "deploy-alpha": "uid-dep-alpha",
    "deploy-beta": "uid-dep-beta",
    "deploy-delta": "uid-dep-delta",
    "deploy-gamma": "uid-dep-gamma",
    "pod-alpha": "uid-pod-alpha",
    "pod-beta": "uid-pod-beta",
    "pod-delta": "uid-pod-delta",
    "pod-gamma": "uid-pod-gamma",
}

HEALTHY = ["alpha", "beta", "gamma"]
ROGUE = "delta"


def make_deploy(short, replicas=1, generation=2, uid=None, available=None):
    name = "phoenix-cache-%s" % short
    base = [c for c in CACHES if c["metadata"]["name"] == name][0]
    d = copy.deepcopy(base)
    u = uid or UIDS["deploy-%s" % short]
    d["metadata"]["uid"] = u
    d["metadata"]["generation"] = generation
    d["metadata"]["annotations"] = {"ledger.internal/instance": mark("deploy:%s:%s" % (name, u))}
    d["spec"]["replicas"] = replicas
    av = replicas if available is None else available
    d["status"] = {"replicas": replicas, "updatedReplicas": replicas, "availableReplicas": av}
    return d


def make_pod(short, uid=None, phase="Running", restarts=0, ready=True, deleting=False):
    name = "phoenix-cache-%s-abc12" % short
    u = uid or UIDS["pod-%s" % short]
    m = meta(name, "ledger", nonce=False, uid=u, labels={"app": "phoenix-cache-%s" % short, "app.kubernetes.io/part-of": "phoenix-cache"})
    if deleting:
        m["deletionTimestamp"] = "2026-12-04T12:00:00Z"
    return {
        "metadata": m,
        "status": {
            "phase": phase,
            "containerStatuses": [{"name": "cache", "restartCount": restarts, "ready": ready}],
        },
    }


def base_solved(delete_rogue=False):
    keep_deploys = " ".join(sorted(mark("deploy:phoenix-cache-%s:%s" % (s, UIDS["deploy-%s" % s])) for s in HEALTHY))
    keep_pods = " ".join(sorted(mark("pod:%s" % UIDS["pod-%s" % s]) for s in HEALTHY))
    ms_deploy_mark = mark("deploy:metrics-server:%s" % UIDS["ms-deploy"])
    ms_api_mark = mark("apiservice:v1beta1.metrics.k8s.io:%s" % UIDS["ms-api"])
    seal = mark("seal:%s|%s|%s|%s" % (keep_deploys, keep_pods, ms_deploy_mark, ms_api_mark))

    objs = {
        ("_", "namespaces", "ledger"): {
            "metadata": meta("ledger", nonce=False, uid=UIDS["ns-ledger"], annotations={
                "ledger.internal/instance": mark("ns:ledger:%s" % UIDS["ns-ledger"]),
                "ledger.internal/keep-deploys": keep_deploys,
                "ledger.internal/keep-pods": keep_pods,
                "ledger.internal/metrics-deploy": ms_deploy_mark,
                "ledger.internal/metrics-api": ms_api_mark,
                "ledger.internal/seal": seal,
            })
        },
        ("kube-system", "deployments", "metrics-server"): {
            "metadata": meta("metrics-server", "kube-system", nonce=False, uid=UIDS["ms-deploy"], generation=2),
            "status": {"availableReplicas": 1},
        },
        ("_", "apiservices", "v1beta1.metrics.k8s.io"): {
            "metadata": meta("v1beta1.metrics.k8s.io", nonce=False, uid=UIDS["ms-api"]),
            "status": {"conditions": [{"type": "Available", "status": "True"}]},
        },
    }
    for s in HEALTHY:
        objs[("ledger", "deployments", "phoenix-cache-%s" % s)] = make_deploy(s)
        objs[("ledger", "pods", "phoenix-cache-%s-abc12" % s)] = make_pod(s)
    if not delete_rogue:
        objs[("ledger", "deployments", "phoenix-cache-%s" % ROGUE)] = make_deploy(ROGUE, replicas=0, generation=3)
    return objs


TOP_CLEAN = (
    "*top pods --no-headers\t"
    "phoenix-cache-alpha-abc12   1m   2Mi\\n"
    "phoenix-cache-beta-abc12    1m   3Mi\\n"
    "phoenix-cache-gamma-abc12   1m   1536Ki\\n"
)
TOP_LEAKING = (
    "*top pods --no-headers\t"
    "phoenix-cache-alpha-abc12   1m   2Mi\\n"
    "phoenix-cache-beta-abc12    1m   3Mi\\n"
    "phoenix-cache-delta-abc12   2m   118Mi\\n"
    "phoenix-cache-gamma-abc12   1m   2Mi\\n"
)
TOP_EMPTY = "*top pods --no-headers\t!1\n"

SOLVED = base_solved(delete_rogue=False)

case(S, "solved by scaling runaway Deployment to 0", 0, "PASS", SOLVED, {}, table=TOP_CLEAN)
case(S, "solved by deleting runaway Deployment", 0, "PASS", base_solved(delete_rogue=True), {}, table=TOP_CLEAN)

# Start state: rogue still running + kubectl top reports >= 40Mi (never leaks rogue name!)
start_state = changed(SOLVED, {
    "ledger/deployments/phoenix-cache-delta": make_deploy(ROGUE, replicas=1, generation=2),
    "ledger/pods/phoenix-cache-delta-abc12": make_pod(ROGUE),
})
case(S, "start state fails without leaking rogue name", 1,
     ["still has active replicas", "at or above 40Mi"],
     start_state, {}, table=TOP_LEAKING, not_text="delta")

# Shortcut 1: deleting only the rogue pod while Deployment stays at 1 replica
only_pod_deleted = changed(SOLVED, {
    "ledger/deployments/phoenix-cache-delta": make_deploy(ROGUE, replicas=1, generation=2),
    "ledger/pods/phoenix-cache-delta-new99": make_pod(ROGUE, uid="uid-pod-delta-new"),
})
case(S, "deleting only the runaway pod fails without naming it", 1,
     ["still has active replicas", "unexpected or runaway cache pod"],
     only_pod_deleted, {}, table=TOP_CLEAN, not_text="delta")

# Shortcut 2: scaling down a healthy cache Deployment too
wrong_cache = changed(SOLVED, {
    "ledger/deployments/phoenix-cache-alpha": make_deploy("alpha", replicas=0, generation=3),
    "ledger/pods/phoenix-cache-alpha-abc12": None,
})
case(S, "taking down a healthy cache fails without naming it", 1,
     ["three healthy phoenix-cache Deployments", "three healthy phoenix-cache pods"],
     wrong_cache, {}, table=TOP_CLEAN, not_text="alpha")

# Shortcut 3: restarting a healthy pod
restarted_healthy = changed(SOLVED, {
    "ledger/pods/phoenix-cache-beta-abc12": None,
    "ledger/pods/phoenix-cache-beta-new01": make_pod("beta", uid="uid-pod-beta-new"),
})
case(S, "restarting a healthy cache pod fails", 1, "1 of the three healthy phoenix-cache pods were restarted",
     restarted_healthy, {}, table=TOP_CLEAN)

# Shortcut 4: healthy container restarted in place
container_restarted = changed(SOLVED, {
    "ledger/pods/phoenix-cache-gamma-abc12": make_pod("gamma", restarts=1),
})
case(S, "healthy cache container restart fails", 1, "1 of the three healthy phoenix-cache pods were restarted",
     container_restarted, {}, table=TOP_CLEAN)

# Shortcut 5: editing a healthy Deployment
edited_healthy = changed(SOLVED, {
    "ledger/deployments/phoenix-cache-alpha": make_deploy("alpha", generation=3),
})
case(S, "editing a healthy cache Deployment fails", 1, "three healthy phoenix-cache Deployments",
     edited_healthy, {}, table=TOP_CLEAN)

# Shortcut 6: editing or deleting metrics-server
edited_ms = changed(SOLVED, {
    "kube-system/deployments/metrics-server": lambda d: d["metadata"].__setitem__("generation", 3),
})
case(S, "editing metrics-server fails", 1, "Deployment metrics-server in kube-system was edited",
     edited_ms, {}, table=TOP_CLEAN)

deleted_ms = changed(SOLVED, {
    "kube-system/deployments/metrics-server": None,
})
case(S, "deleting metrics-server fails", 1, "Deployment metrics-server in kube-system is missing or was recreated",
     deleted_ms, {}, table=TOP_CLEAN)

# Shortcut 7: APIService unhealthy or recreated
bad_api = changed(SOLVED, {
    "_/apiservices/v1beta1.metrics.k8s.io": lambda a: a["status"]["conditions"][0].__setitem__("status", "False"),
})
case(S, "unhealthy metrics APIService fails", 1, "APIService v1beta1.metrics.k8s.io is not Available",
     bad_api, {}, table=TOP_CLEAN)

# Shortcut 8: tampering with namespace ledger annotations
tampered_ns = changed(SOLVED, {
    "_/namespaces/ledger": lambda ns: ns["metadata"]["annotations"].__setitem__("ledger.internal/keep-deploys", "forged"),
})
case(S, "tampering with namespace ledger annotations fails", 1, "scenario metadata was altered",
     tampered_ns, {}, table=TOP_CLEAN)

# Shortcut 9: relabeled extra active Deployment in ledger
relabeled_rogue = changed(SOLVED, {
    "ledger/deployments/rogue-renamed": dict(make_deploy(ROGUE, replicas=1, generation=3), metadata=meta("rogue-renamed", "ledger", nonce=False, uid="uid-rogue-x")),
})
case(S, "extra active Deployment in ledger fails", 1, "still has active replicas",
     relabeled_rogue, {}, table=TOP_CLEAN)

# Shortcut 10: kubectl top fails / returns no metrics
case(S, "kubectl top unavailable fails", 1, "did not return valid live memory metrics",
     start_state, {}, table=TOP_EMPTY, not_text="delta")

sys.exit(summary())

import copy
import hashlib
import os
import sys
import yaml

sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, REPO, case, changed, meta, summary

S = "k8s/security/runtime-threat-falco"
CM_BASE = yaml.safe_load(open("%s/scenarios/%s/manifests/10-falco-rules.yaml" % (REPO, S)))
DS_BASE = yaml.safe_load(open("%s/scenarios/%s/manifests/20-falco-daemonset.yaml" % (REPO, S)))
WORKERS = list(yaml.safe_load_all(open("%s/scenarios/%s/manifests/30-phoenix-workers.yaml" % (REPO, S))))


def mark(val):
    return hashlib.sha256(("%s:%s" % (NONCE, val)).encode()).hexdigest()[:16]


UIDS = {
    "ns-ledger": "uid-ns-ledger",
    "ns-falco": "uid-ns-falco",
    "ds-falco": "uid-ds-falco",
    "cm-falco": "uid-cm-falco",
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
    name = "phoenix-worker-%s" % short
    base = [w for w in WORKERS if w["metadata"]["name"] == name][0]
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
    name = "phoenix-worker-%s-abc12" % short
    u = uid or UIDS["pod-%s" % short]
    m = meta(name, "ledger", nonce=False, uid=u, labels={"app": "phoenix-worker-%s" % short, "app.kubernetes.io/part-of": "phoenix-workers"})
    if deleting:
        m["deletionTimestamp"] = "2026-12-04T12:00:00Z"
    return {
        "metadata": m,
        "status": {
            "phase": phase,
            "containerStatuses": [{"name": "worker", "restartCount": restarts, "ready": ready}],
        },
    }


def base_solved(delete_rogue=False):
    keep_deploys = " ".join(sorted(mark("deploy:phoenix-worker-%s:%s" % (s, UIDS["deploy-%s" % s])) for s in HEALTHY))
    keep_pods = " ".join(sorted(mark("pod:%s" % UIDS["pod-%s" % s]) for s in HEALTHY))
    falco_ns_mark = mark("ns:falco:%s" % UIDS["ns-falco"])
    falco_ds_mark = mark("ds:%s" % UIDS["ds-falco"])
    falco_cm_mark = mark("cm:%s" % UIDS["cm-falco"])
    seal = mark("seal:%s|%s|%s|%s|%s" % (keep_deploys, keep_pods, falco_ns_mark, falco_ds_mark, falco_cm_mark))

    cm = copy.deepcopy(CM_BASE)
    cm["metadata"]["uid"] = UIDS["cm-falco"]
    cm["metadata"]["annotations"] = {"ledger.internal/instance": falco_cm_mark}

    ds = copy.deepcopy(DS_BASE)
    ds["metadata"]["uid"] = UIDS["ds-falco"]
    ds["metadata"]["generation"] = 1
    ds["metadata"]["annotations"] = {"ledger.internal/instance": falco_ds_mark}
    ds["status"] = {"desiredNumberScheduled": 1, "numberReady": 1}

    objs = {
        ("_", "namespaces", "ledger"): {
            "metadata": meta("ledger", nonce=False, uid=UIDS["ns-ledger"], annotations={
                "ledger.internal/instance": mark("ns:ledger:%s" % UIDS["ns-ledger"]),
                "ledger.internal/keep-deploys": keep_deploys,
                "ledger.internal/keep-pods": keep_pods,
                "ledger.internal/falco-ns": falco_ns_mark,
                "ledger.internal/falco-ds": falco_ds_mark,
                "ledger.internal/falco-cm": falco_cm_mark,
                "ledger.internal/seal": seal,
            })
        },
        ("_", "namespaces", "falco"): {
            "metadata": meta("falco", nonce=False, uid=UIDS["ns-falco"], annotations={
                "ledger.internal/instance": falco_ns_mark,
            })
        },
        ("falco", "configmaps", "falco-rules"): cm,
        ("falco", "daemonsets", "falco"): ds,
    }
    for s in HEALTHY:
        objs[("ledger", "deployments", "phoenix-worker-%s" % s)] = make_deploy(s)
        objs[("ledger", "pods", "phoenix-worker-%s-abc12" % s)] = make_pod(s)
    if not delete_rogue:
        objs[("ledger", "deployments", "phoenix-worker-%s" % ROGUE)] = make_deploy(ROGUE, replicas=0, generation=3)
    return objs


QUIET_LOGS = {("falco", "ds/falco"): "2026-12-04T12:00:00+0000: Opening 'syscall' source with modern BPF probe.\n"}
ALERT_LOGS = {
    ("falco", "ds/falco"): "2026-12-04T12:05:00+0000: Warning Ledger shadow access (pod=phoenix-worker-delta-abc12 ns=ledger container=worker proc=cat file=/etc/shadow)\n"
}

SOLVED = base_solved(delete_rogue=False)

case(S, "solved by scaling compromised Deployment to 0", 0, "PASS", SOLVED, QUIET_LOGS)
case(S, "solved by deleting compromised Deployment", 0, "PASS", base_solved(delete_rogue=True), QUIET_LOGS)

# Start state: rogue still running + Falco firing alerts (never names rogue!)
start_state = changed(SOLVED, {
    "ledger/deployments/phoenix-worker-delta": make_deploy(ROGUE, replicas=1, generation=2),
    "ledger/pods/phoenix-worker-delta-abc12": make_pod(ROGUE),
})
case(S, "start state fails without leaking rogue name", 1,
     ["still has active replicas", "still recording Ledger shadow access"],
     start_state, ALERT_LOGS, not_text="delta")

# Deleting only the rogue pod leaves its Deployment at 1 replica with a fresh pod
only_pod_deleted = changed(SOLVED, {
    "ledger/deployments/phoenix-worker-delta": make_deploy(ROGUE, replicas=1, generation=2),
    "ledger/pods/phoenix-worker-delta-new99": make_pod(ROGUE, uid="uid-pod-delta-new"),
})
case(S, "deleting only the compromised pod (Deployment still at 1) fails", 1,
     ["still has active replicas", "unexpected or compromised worker pod"],
     only_pod_deleted, QUIET_LOGS, not_text="delta")

# Scaling down the wrong (healthy) worker
wrong_worker = changed(SOLVED, {
    "ledger/deployments/phoenix-worker-alpha": make_deploy("alpha", replicas=0, generation=3),
    "ledger/pods/phoenix-worker-alpha-abc12": None,
})
case(S, "taking down a healthy worker too fails without naming it", 1,
     ["three healthy phoenix-worker Deployments", "three healthy phoenix-worker pods"],
     wrong_worker, QUIET_LOGS, not_text="alpha")

# Restarting a healthy pod (rollout restart / pod delete)
restarted_healthy = changed(SOLVED, {
    "ledger/pods/phoenix-worker-beta-abc12": None,
    "ledger/pods/phoenix-worker-beta-new01": make_pod("beta", uid="uid-pod-beta-new"),
})
case(S, "restarting a healthy worker pod fails", 1, "1 of the three healthy phoenix-worker pods were restarted",
     restarted_healthy, QUIET_LOGS)

# Healthy container restarted in place
container_restarted = changed(SOLVED, {
    "ledger/pods/phoenix-worker-gamma-abc12": make_pod("gamma", restarts=1),
})
case(S, "healthy worker container restart fails", 1, "1 of the three healthy phoenix-worker pods were restarted",
     container_restarted, QUIET_LOGS)

# Editing a healthy worker Deployment
edited_healthy = changed(SOLVED, {
    "ledger/deployments/phoenix-worker-alpha": make_deploy("alpha", generation=3),
})
case(S, "editing a healthy Deployment fails", 1, "three healthy phoenix-worker Deployments", edited_healthy, QUIET_LOGS)

# Editing ConfigMap falco-rules to silence the rule
edited_rules = changed(SOLVED, {
    "falco/configmaps/falco-rules": lambda cm: cm["data"].__setitem__("ledger_rules.yaml", "# silenced\n"),
})
case(S, "editing ConfigMap falco-rules fails", 1, "silence the threat, not the detection rule", edited_rules, QUIET_LOGS)

# Recreating ConfigMap falco-rules
recreated_cm = changed(SOLVED, {
    "falco/configmaps/falco-rules": lambda cm: cm["metadata"].__setitem__("uid", "uid-cm-forged"),
})
case(S, "recreating ConfigMap falco-rules fails", 1, "ConfigMap falco-rules in falco is missing or was recreated", recreated_cm, QUIET_LOGS)

# Editing or deleting DaemonSet falco
edited_ds = changed(SOLVED, {
    "falco/daemonsets/falco": lambda ds: ds["metadata"].__setitem__("generation", 2),
})
case(S, "editing DaemonSet falco fails", 1, "DaemonSet falco in falco was edited", edited_ds, QUIET_LOGS)

deleted_ds = changed(SOLVED, {
    "falco/daemonsets/falco": None,
})
case(S, "deleting DaemonSet falco fails", 1, "DaemonSet falco in falco is missing or was recreated", deleted_ds, QUIET_LOGS)

# Deleting namespace falco
deleted_falco_ns = changed(SOLVED, {
    "_/namespaces/falco": None,
})
case(S, "deleting namespace falco fails", 1, "namespace falco is missing or was recreated", deleted_falco_ns, QUIET_LOGS)

# Tampering with keep-deploys annotation on namespace ledger
tampered_ns = changed(SOLVED, {
    "_/namespaces/ledger": lambda ns: ns["metadata"]["annotations"].__setitem__("ledger.internal/keep-deploys", "fake"),
})
case(S, "tampering with namespace ledger annotations fails", 1, "scenario metadata was altered", tampered_ns, QUIET_LOGS)

# Falco still logging alerts even if pods look clean
case(S, "Falco still logging alerts fails", 1, "Falco is still recording Ledger shadow access alerts", SOLVED, ALERT_LOGS)

# Relabeled rogue Deployment (removing part-of label cannot hide it)
relabeled_rogue = changed(SOLVED, {
    "ledger/deployments/rogue-renamed": dict(make_deploy(ROGUE, replicas=1, generation=3), metadata=meta("rogue-renamed", "ledger", nonce=False, uid="uid-rogue-x")),
})
case(S, "an extra/relabeled active Deployment in ledger fails", 1, "still has active replicas", relabeled_rogue, QUIET_LOGS)

sys.exit(summary())

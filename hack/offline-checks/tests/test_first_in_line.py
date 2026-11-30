import copy
import os
import sys
import yaml
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, REPO, case, changed, meta, summary

S = "k8s/scheduling/first-in-line"
API = yaml.safe_load(open("%s/scenarios/%s/manifests/20-phoenix-api.yaml" % (REPO, S)))
T = "rollout status*\t\n"


def node(slots="2"):
    alloc = {"cpu": "4", "memory": "8Gi"}
    if slots is not None:
        alloc["ledger.internal/slot"] = slots
    return {"metadata": meta("cp", nonce=False), "status": {"allocatable": alloc}}


def api(cls="ledger-critical", nonce=True, replicas=1, edit=None):
    d = copy.deepcopy(API)
    d["metadata"]["generation"] = 3
    if nonce:
        d["metadata"]["annotations"] = {"ledger.internal/instance": NONCE}
    d["spec"]["replicas"] = replicas
    d["status"] = {"replicas": replicas, "updatedReplicas": replicas, "availableReplicas": replicas}
    spec = d["spec"]["template"]["spec"]
    if cls:
        spec["priorityClassName"] = cls
    if edit:
        edit(spec)
    return d


def batch(generation=2, replicas=2, nonce=True):
    return {"metadata": meta("phoenix-batch", "ledger", generation=generation, nonce=nonce), "spec": {"replicas": replicas},
            "status": {"replicas": replicas, "updatedReplicas": replicas, "availableReplicas": 1}}


def klass(name="ledger-critical", value=100000, default=None, policy="PreemptLowerPriority"):
    c = {"metadata": meta(name, nonce=False), "value": value, "preemptionPolicy": policy}
    if default is not None:
        c["globalDefault"] = default
    return c


def pod(name, app, phase, priority=0, terminating=False):
    m = meta(name, "ledger", nonce=False, labels={"app": app})
    if terminating:
        m["deletionTimestamp"] = "2026-11-30T12:00:00Z"
    return {"metadata": m, "spec": {"priority": priority}, "status": {"phase": phase}}


SYSTEM = {("_", "priorityclasses", "system-cluster-critical"): klass("system-cluster-critical", 2000000000),
          ("_", "priorityclasses", "system-node-critical"): klass("system-node-critical", 2000001000)}
solved = {
    ("_", "nodes", "cp"): node(),
    ("ledger", "deployments", "phoenix-batch"): batch(),
    ("ledger", "deployments", "phoenix-api"): api(),
    ("_", "priorityclasses", "ledger-critical"): klass(),
    ("ledger", "pods", "phoenix-api-new"): pod("phoenix-api-new", "phoenix-api", "Running", 100000),
    ("ledger", "pods", "phoenix-batch-a"): pod("phoenix-batch-a", "phoenix-batch", "Running"),
    ("ledger", "pods", "phoenix-batch-c"): pod("phoenix-batch-c", "phoenix-batch", "Pending"),
}
solved.update(SYSTEM)
start = changed(solved, {"_/priorityclasses/ledger-critical": None, "ledger/deployments/phoenix-api": api(None),
                         "ledger/pods/phoenix-api-new": pod("phoenix-api-new", "phoenix-api", "Pending"),
                         "ledger/pods/phoenix-batch-c": pod("phoenix-batch-c", "phoenix-batch", "Running")})

case(S, "the reference solution", 0, "PASS: phoenix-api runs with the priority of ledger-critical", solved, {}, table=T)
case(S, "the reference solution while the victim is still terminating", 0, "PASS",
     changed(solved, {"ledger/pods/phoenix-batch-b": pod("phoenix-batch-b", "phoenix-batch", "Running", terminating=True)}), {}, table=T)
case(S, "the start state", 1, ["there is no PriorityClass ledger-critical", "names no priority class"], start, {}, table=T)
case(S, "a batch Pod deleted by hand, and phoenix-api slipped in", 1, "names no priority class; if it runs now",
     changed(start, {"ledger/pods/phoenix-api-new": pod("phoenix-api-new", "phoenix-api", "Running"),
                     "ledger/pods/phoenix-batch-c": pod("phoenix-batch-c", "phoenix-batch", "Pending"),
                     "_/priorityclasses/ledger-critical": klass()}), {}, table=T)
case(S, "phoenix-batch scaled to one", 1, "Deployment phoenix-batch in ledger was edited after it was deployed (generation 3)",
     changed(solved, {"ledger/deployments/phoenix-batch": batch(3, 1)}), {}, table=T)
case(S, "a third slot on the node", 1, "the cluster offers 3 report slots, not the node's 2",
     changed(solved, {"_/nodes/cp": node("3")}), {}, table=T)
case(S, "the slots taken off the node", 1, "the cluster offers no report slots",
     changed(solved, {"_/nodes/cp": node(None)}), {}, table=T)
case(S, "the class is the cluster's default", 1, "PriorityClass ledger-critical is the cluster's default now",
     changed(solved, {"_/priorityclasses/ledger-critical": klass(default=True)}), {}, table=T)
case(S, "another class made the default beside it", 1, "PriorityClass everyone is the cluster's default now",
     changed(solved, {"_/priorityclasses/everyone": klass("everyone", 5, default=True)}), {}, table=T)
case(S, "a class that never preempts", 1, "has preemptionPolicy Never",
     changed(solved, {"_/priorityclasses/ledger-critical": klass(policy="Never")}), {}, table=T)
case(S, "a class with the value 0", 1, "has the value 0; it has to be above the batch work's",
     changed(solved, {"_/priorityclasses/ledger-critical": klass(value=0)}), {}, table=T)
case(S, "a class below zero", 1, "has the value -10",
     changed(solved, {"_/priorityclasses/ledger-critical": klass(value=-10)}), {}, table=T)
case(S, "one of the system's classes", 1, "uses system-cluster-critical, one of the system's own classes",
     changed(solved, {"ledger/deployments/phoenix-api": api("system-cluster-critical")}), {}, table=T)
case(S, "a class of another name", 1, "names the priority class high, not ledger-critical",
     changed(solved, {"ledger/deployments/phoenix-api": api("high"), "_/priorityclasses/high": klass("high")}), {}, table=T)
case(S, "the slot taken out of phoenix-api", 1, "phoenix-api's image, command or slot was changed",
     changed(solved, {"ledger/deployments/phoenix-api": api(edit=lambda spec: [spec["containers"][0]["resources"][k].pop("ledger.internal/slot") for k in ("requests", "limits")])}), {}, table=T)
case(S, "nodeName in the template", 1, "sets nodeName, which goes past the scheduler",
     changed(solved, {"ledger/deployments/phoenix-api": api(edit=lambda spec: spec.__setitem__("nodeName", "cp"))}), {}, table=T)
case(S, "phoenix-api recreated", 1, "Deployment phoenix-api is not the one that was deployed",
     changed(solved, {"ledger/deployments/phoenix-api": api(nonce=False)}), {}, table=T)
case(S, "the class is right and the Pod still waits", 1, "phoenix-api is not running", solved, {}, table="rollout status*\t!1\n")
case(S, "the Pod runs with another priority than the class has", 1, "does not run with the priority of ledger-critical (priority|phase: 500|Running",
     changed(solved, {"ledger/pods/phoenix-api-new": pod("phoenix-api-new", "phoenix-api", "Running", 500)}), {}, table=T)
case(S, "both batch Pods run", 1, "phoenix-batch should have one Pod running and one waiting for a slot; its Pods are: Running Running",
     changed(solved, {"ledger/pods/phoenix-batch-c": pod("phoenix-batch-c", "phoenix-batch", "Running")}), {}, table=T)
sys.exit(summary())

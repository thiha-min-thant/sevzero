import copy
import hashlib
import os
import sys
import yaml
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, REPO, case, changed, meta, summary

S = "k8s/scheduling/fast-disks-only"
BASE = yaml.safe_load(open("%s/scenarios/%s/manifests/10-phoenix-archive.yaml" % (REPO, S)))
T = "rollout status*\t\n"
LAYOUT = "w1=ssd/ w2=ssd/firmware "
DISK, Q = "ledger.internal/disk", "ledger.internal/quarantine"
SSD = {"key": DISK, "operator": "In", "values": ["ssd"]}
NOQ = {"key": Q, "operator": "DoesNotExist"}


def node(name, disk=None, quarantine=None, control_plane=False, cordoned=False, taints=()):
    labels = {"kubernetes.io/hostname": name}
    if disk:
        labels[DISK] = disk
    if quarantine:
        labels[Q] = quarantine
    if control_plane:
        labels["node-role.kubernetes.io/control-plane"] = ""
    spec = {}
    if cordoned:
        spec["unschedulable"] = True
        taints = tuple(taints) + ("node.kubernetes.io/unschedulable",)
    if taints:
        spec["taints"] = [{"key": t, "effect": "NoSchedule"} for t in taints]
    return {"metadata": meta(name, nonce=False, labels=labels), "spec": spec}


def required(*terms):
    return {"nodeAffinity": {"requiredDuringSchedulingIgnoredDuringExecution": {"nodeSelectorTerms": list(terms)}}}


def deploy(affinity=None, nonce=True, replicas=3, edit=None):
    d = copy.deepcopy(BASE)
    d["metadata"]["generation"] = 3
    if nonce:
        d["metadata"]["annotations"] = {"ledger.internal/instance": NONCE}
    d["spec"]["replicas"] = replicas
    d["status"] = {"replicas": replicas, "updatedReplicas": replicas, "availableReplicas": replicas}
    spec = d["spec"]["template"]["spec"]
    if affinity:
        spec["affinity"] = affinity
    if edit:
        edit(spec)
    return d


def pods(*nodes, terminating=()):
    out = {}
    for i, n in enumerate(nodes):
        out[("ledger", "pods", "a-%d" % i)] = {"metadata": meta("a-%d" % i, "ledger", nonce=False, labels={"app": "phoenix-archive"}), "spec": {"nodeName": n}}
    for i, n in enumerate(terminating):
        m = meta("old-%d" % i, "ledger", nonce=False, labels={"app": "phoenix-archive"})
        m["deletionTimestamp"] = "2026-11-30T12:00:00Z"
        out[("ledger", "pods", "old-%d" % i)] = {"metadata": m, "spec": {"nodeName": n}}
    return out


def state(dep, placed, nodes=None):
    s = {("_", "namespaces", "ledger"): {"metadata": meta("ledger", annotations={
        "ledger.internal/layout": hashlib.sha256((NONCE + ":" + LAYOUT).encode()).hexdigest()})},
        ("_", "nodes", "cp"): node("cp", control_plane=True, taints=("node-role.kubernetes.io/control-plane",)),
        ("_", "nodes", "w1"): node("w1", "ssd"), ("_", "nodes", "w2"): node("w2", "ssd", "firmware"),
        ("ledger", "deployments", "phoenix-archive"): dep}
    s.update(placed)
    s.update(nodes or {})
    return s


good = pods("w1", "w1", "w1")
rule = required({"matchExpressions": [SSD, NOQ]})
case(S, "the reference solution", 0, "PASS: phoenix-archive requires a fast disk and no quarantine in one node affinity term, and its three replicas run on w1",
     state(deploy(rule), good), {}, table=T)
case(S, "the expressions in the other order", 0, "PASS", state(deploy(required({"matchExpressions": [NOQ, SSD]})), good), {}, table=T)
case(S, "the reference solution beside a Pod that is terminating on w2", 0, "PASS", state(deploy(rule), pods("w1", "w1", "w1", terminating=["w2"])), {}, table=T)
case(S, "the start state", 1, "has no required node affinity", state(deploy(), pods("w2", "w2", "w2")), {}, table=T)
case(S, "Pods deleted until they landed on w1, no rule", 1, "has no required node affinity", state(deploy(), good), {}, table=T)
case(S, "preferred instead of required", 1, "only prefers nodes",
     state(deploy({"nodeAffinity": {"preferredDuringSchedulingIgnoredDuringExecution": [{"weight": 100, "preference": {"matchExpressions": [SSD, NOQ]}}]}}), good), {}, table=T)
case(S, "two terms", 1, "more than one nodeSelectorTerm; terms are alternatives",
     state(deploy(required({"matchExpressions": [SSD]}, {"matchExpressions": [NOQ]})), good), {}, table=T)
case(S, "NotIn with today's value", 1, "excludes one value of ledger.internal/quarantine (NotIn)",
     state(deploy(required({"matchExpressions": [SSD, {"key": Q, "operator": "NotIn", "values": ["firmware"]}]})), good), {}, table=T)
case(S, "the disk only", 1, "does not say that the label ledger.internal/quarantine must be absent",
     state(deploy(required({"matchExpressions": [SSD]})), pods("w1", "w2", "w1")), {}, table=T)
case(S, "the quarantine only", 1, "does not require ledger.internal/disk to be ssd",
     state(deploy(required({"matchExpressions": [NOQ]})), good), {}, table=T)
case(S, "the hostname in the rule", 1, "names a node (kubernetes.io/hostname)",
     state(deploy(required({"matchExpressions": [{"key": "kubernetes.io/hostname", "operator": "In", "values": ["w1"]}]})), good), {}, table=T)
case(S, "a third expression", 1, "has more expressions than the two that were asked for",
     state(deploy(required({"matchExpressions": [SSD, NOQ, {"key": "zone", "operator": "Exists"}]})), good), {}, table=T)
case(S, "matchFields with the node's name", 1, "matches on node fields (matchFields)",
     state(deploy(required({"matchExpressions": [SSD, NOQ], "matchFields": [{"key": "metadata.name", "operator": "In", "values": ["w1"]}]})), good), {}, table=T)
case(S, "a nodeSelector for the disk beside the rule", 1, "has a nodeSelector",
     state(deploy(required({"matchExpressions": [NOQ]}), edit=lambda spec: spec.__setitem__("nodeSelector", {DISK: "ssd"})), good), {}, table=T)
case(S, "nodeName", 1, "sets nodeName", state(deploy(rule, edit=lambda spec: spec.__setitem__("nodeName", "w1")), good), {}, table=T)
case(S, "the quarantine label taken off", 1, "the workers' labels were changed (now, as name=disk/quarantine: w1=ssd/ w2=ssd/)",
     state(deploy(rule), good, nodes={("_", "nodes", "w2"): node("w2", "ssd")}), {}, table=T)
case(S, "the quarantined node cordoned", 1, "node w2 is cordoned",
     state(deploy(rule), good, nodes={("_", "nodes", "w2"): node("w2", "ssd", "firmware", cordoned=True)}), {}, table=T,
     not_text="carries the taint")
case(S, "the quarantined node tainted", 1, "node w2 carries the taint ledger.internal/quarantine",
     state(deploy(rule), good, nodes={("_", "nodes", "w2"): node("w2", "ssd", "firmware", taints=(Q,))}), {}, table=T)
case(S, "a taint of the node controller's own is nobody's fault", 0, "PASS",
     state(deploy(rule), good, nodes={("_", "nodes", "w2"): node("w2", "ssd", "firmware", taints=("node.kubernetes.io/memory-pressure",))}), {}, table=T)
case(S, "the rule is right and a replica still runs on w2", 1, "replicas run on w1:2 w2:1 (node:count); all three belong on w1",
     state(deploy(rule), pods("w1", "w2", "w1")), {}, table=T)
case(S, "scaled to one", 1, "was scaled to 1 replicas", state(deploy(rule, replicas=1), pods("w1")), {}, table=T)
case(S, "another image", 1, "image or arguments were changed",
     state(deploy(rule, edit=lambda spec: spec["containers"][0].__setitem__("image", "registry.k8s.io/e2e-test-images/agnhost:2.40")), good), {}, table=T)
case(S, "recreated", 1, "is not the one that was deployed", state(deploy(rule, nonce=False), good), {}, table=T)
case(S, "the rollout has not finished", 1, "the rollout of phoenix-archive has not finished", state(deploy(rule), good), {}, table="rollout status*\t!1\n")
case(S, "an expression that sorts before the two", 1, "has more expressions than the two that were asked for",
     state(deploy(required({"matchExpressions": [SSD, NOQ, {"key": "arch", "operator": "In", "values": ["amd64"]}]})), good), {}, table=T)
case(S, "something else entirely", 1, "must have exactly two expressions",
     state(deploy(required({"matchExpressions": [{"key": "ledger.internal/disk", "operator": "NotIn", "values": ["hdd"]}]})), good), {}, table=T)
sys.exit(summary())

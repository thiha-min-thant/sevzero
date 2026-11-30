import hashlib
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/scheduling/two-and-two"
ZONES = "w1=zone-a w2=zone-b "
ROLLOUT = "rollout status*\t\n"


def node(name, zone=None, control_plane=False):
    labels = {"kubernetes.io/hostname": name}
    if zone:
        labels["topology.kubernetes.io/zone"] = zone
    if control_plane:
        labels["node-role.kubernetes.io/control-plane"] = ""
    return {"metadata": meta(name, nonce=False, labels=labels)}


def constraint(skew=1, key="topology.kubernetes.io/zone", when="DoNotSchedule", app="phoenix-api", keys=True, expressions=None):
    c = {"maxSkew": skew, "topologyKey": key, "whenUnsatisfiable": when}
    if expressions is not None:
        c["labelSelector"] = {"matchExpressions": expressions}
    else:
        c["labelSelector"] = {"matchLabels": {"app": app}}
    if keys:
        c["matchLabelKeys"] = ["pod-template-hash"]
    return c


def deploy(constraints=None, replicas=4, image="registry.k8s.io/e2e-test-images/agnhost:2.57", nonce=True, **pod):
    spec = {"containers": [{"name": "server", "image": image, "args": ["netexec", "--http-port=8080"]}]}
    if constraints:
        spec["topologySpreadConstraints"] = constraints
    spec.update(pod)
    return {"metadata": meta("phoenix-api", "ledger", nonce=nonce, generation=3),
            "spec": {"replicas": replicas, "template": {"metadata": {"labels": {"app": "phoenix-api"}}, "spec": spec}},
            "status": {"replicas": replicas, "updatedReplicas": replicas, "availableReplicas": replicas}}


def pods(*nodes, terminating=()):
    out = {}
    for i, n in enumerate(nodes):
        out[("ledger", "pods", "phoenix-api-%d" % i)] = {
            "metadata": meta("phoenix-api-%d" % i, "ledger", nonce=False, labels={"app": "phoenix-api"}), "spec": {"nodeName": n}}
    for i, n in enumerate(terminating):
        m = meta("phoenix-api-old-%d" % i, "ledger", nonce=False, labels={"app": "phoenix-api"})
        m["deletionTimestamp"] = "2026-11-30T12:00:00Z"
        out[("ledger", "pods", "phoenix-api-old-%d" % i)] = {"metadata": m, "spec": {"nodeName": n}}
    return out


def state(dep, placed, nodes=None, **kw):
    s = {("_", "namespaces", "ledger"): {"metadata": meta("ledger", annotations={
        "ledger.internal/zones": hashlib.sha256((NONCE + ":" + ZONES).encode()).hexdigest()})},
        ("_", "nodes", "cp"): node("cp", control_plane=True),
        ("_", "nodes", "w1"): node("w1", "zone-a"), ("_", "nodes", "w2"): node("w2", "zone-b"),
        ("ledger", "deployments", "phoenix-api"): dep}
    s.update(placed)
    s.update(nodes or {})
    return s


two_two = pods("w1", "w1", "w2", "w2")
case(S, "the reference solution", 0, "PASS: phoenix-api is spread over the zones", state(deploy([constraint()]), two_two), {}, table=ROLLOUT)
case(S, "the start state", 1, "has no topologySpreadConstraints", state(deploy(), pods("w1", "w1", "w1", "w1")), {}, table=ROLLOUT)
case(S, "two Pods deleted by hand, no constraint", 1, "has no topologySpreadConstraints", state(deploy(), two_two), {}, table=ROLLOUT)
case(S, "ScheduleAnyway", 1, "the constraint says ScheduleAnyway", state(deploy([constraint(when="ScheduleAnyway")]), two_two), {}, table=ROLLOUT)
case(S, "maxSkew 2", 1, "the constraint must be maxSkew 1", state(deploy([constraint(skew=2)]), two_two), {}, table=ROLLOUT)
case(S, "over hostnames instead of zones", 1, "the constraint must be maxSkew 1",
     state(deploy([constraint(key="kubernetes.io/hostname")]), two_two), {}, table=ROLLOUT)
case(S, "a selector for other Pods", 1, "labelSelector does not select phoenix-api's Pods",
     state(deploy([constraint(app="phoenix-web")]), two_two), {}, table=ROLLOUT)
case(S, "the selector as an expression", 0, "PASS",
     state(deploy([constraint(expressions=[{"key": "app", "operator": "In", "values": ["phoenix-api"]}])]), two_two), {}, table=ROLLOUT)
case(S, "two constraints", 1, "more than one topology spread constraint",
     state(deploy([constraint(), constraint(key="kubernetes.io/hostname")]), two_two), {}, table=ROLLOUT)
case(S, "right constraint, three and one", 1, "stand zone-a:3 zone-b:1, not two and two",
     state(deploy([constraint(keys=False)]), pods("w1", "w1", "w1", "w2")), {}, table=ROLLOUT)
case(S, "two and two beside a Pod that is terminating", 0, "PASS",
     state(deploy([constraint()]), pods("w1", "w2", "w1", "w2", terminating=["w1"])), {}, table=ROLLOUT)
case(S, "a node selector per zone", 1, "names nodes (nodeName, nodeSelector or affinity)",
     state(deploy([constraint()], nodeSelector={"topology.kubernetes.io/zone": "zone-b"}), two_two), {}, table=ROLLOUT)
case(S, "node affinity", 1, "names nodes (nodeName, nodeSelector or affinity)",
     state(deploy([constraint()], affinity={"nodeAffinity": {"requiredDuringSchedulingIgnoredDuringExecution": {"nodeSelectorTerms": []}}}), two_two), {}, table=ROLLOUT)
case(S, "the nodes relabelled", 1, "the workers' zone labels were changed (now: w1=zone-a w2=zone-a)",
     state(deploy([constraint()]), two_two, nodes={("_", "nodes", "w2"): node("w2", "zone-a")}), {}, table=ROLLOUT)
case(S, "another image", 1, "image or arguments were changed",
     state(deploy([constraint()], image="registry.k8s.io/e2e-test-images/agnhost:2.50"), two_two), {}, table=ROLLOUT)
case(S, "scaled to two", 1, "was scaled to 2 replicas", state(deploy([constraint()], replicas=2), pods("w1", "w2")), {}, table=ROLLOUT)
case(S, "the Deployment recreated", 1, "is not the one that was deployed", state(deploy([constraint()], nonce=False), two_two), {}, table=ROLLOUT)
case(S, "the rollout has not finished", 1, "the rollout of phoenix-api has not finished",
     state(deploy([constraint()]), two_two), {}, table="rollout status*\t!1\n")
sys.exit(summary())

import copy
import os
import sys
import yaml
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, REPO, case, meta, summary

S = "k8s/security/profile-on-the-node"
ROLLOUT = "rollout status*\t\n"
BASE = yaml.safe_load(open("%s/scenarios/%s/manifests/10-phoenix-importer.yaml" % (REPO, S)))
LOCAL = {"type": "Localhost", "localhostProfile": "ledger/no-chmod.json"}


def deploy(pod_profile="keep", container_profile=None, edit=None, nonce=True, replicas=1):
    d = copy.deepcopy(BASE)
    d["metadata"]["generation"] = 3
    if nonce:
        d["metadata"]["annotations"] = {"ledger.internal/instance": NONCE}
    d["spec"]["replicas"] = replicas
    d["status"] = {"replicas": replicas, "updatedReplicas": replicas, "availableReplicas": replicas}
    spec = d["spec"]["template"]["spec"]
    if pod_profile is None:
        spec["securityContext"].pop("seccompProfile", None)
    elif pod_profile != "keep":
        spec["securityContext"]["seccompProfile"] = pod_profile
    if container_profile is not None:
        spec["containers"][0].setdefault("securityContext", {})["seccompProfile"] = container_profile
    if edit:
        edit(spec)
    return d


def state(dep, pods=("phoenix-importer-new",), terminating=()):
    s = {("ledger", "deployments", "phoenix-importer"): dep}
    for name in pods:
        s[("ledger", "pods", name)] = {"metadata": meta(name, "ledger", nonce=False, labels={"app": "phoenix-importer"})}
    for name in terminating:
        m = meta(name, "ledger", nonce=False, labels={"app": "phoenix-importer"})
        m["deletionTimestamp"] = "2026-11-30T12:00:00Z"
        s[("ledger", "pods", name)] = {"metadata": m}
    return s


def log(line, pod="phoenix-importer-new"):
    return {("ledger", pod): "2026-11-30T12:00:00Z phoenix-importer: chmod allowed\n2026-11-30T12:00:05Z phoenix-importer: %s\n" % line}


refused, allowed = log("chmod refused"), log("chmod allowed")
case(S, "the reference solution: the pod's profile", 0, "PASS", state(deploy(LOCAL)), refused, table=ROLLOUT)
case(S, "the profile on the container instead", 0, "PASS", state(deploy(None, LOCAL)), refused, table=ROLLOUT)
case(S, "the container's profile wins over the pod's", 0, "PASS", state(deploy({"type": "RuntimeDefault"}, LOCAL)), refused, table=ROLLOUT)
case(S, "the start state", 1, "still runs with seccomp switched off (Unconfined)", state(deploy()), allowed, table=ROLLOUT)
case(S, "RuntimeDefault", 1, "runs under the runtime's default profile", state(deploy({"type": "RuntimeDefault"})), allowed, table=ROLLOUT)
case(S, "the absolute path", 1, "names the profile '/var/lib/kubelet/seccomp/ledger/no-chmod.json'",
     state(deploy({"type": "Localhost", "localhostProfile": "/var/lib/kubelet/seccomp/ledger/no-chmod.json"})), allowed, table=ROLLOUT)
case(S, "the file name without its directory", 1, "names the profile 'no-chmod.json'",
     state(deploy({"type": "Localhost", "localhostProfile": "no-chmod.json"})), allowed, table=ROLLOUT)
case(S, "no profile anywhere", 1, "has no seccomp profile set", state(deploy(None)), allowed, table=ROLLOUT)
case(S, "a container profile that switches it off again", 1, "still runs with seccomp switched off",
     state(deploy(LOCAL, {"type": "Unconfined"})), allowed, table=ROLLOUT)
case(S, "the chmod taken out of the command", 1, "image, command or another security setting was changed",
     state(deploy(LOCAL, edit=lambda spec: spec["containers"][0].__setitem__("command", ["/bin/sh", "-c", "sleep 3600"]))), refused, table=ROLLOUT)
case(S, "another image", 1, "image, command or another security setting was changed",
     state(deploy(LOCAL, edit=lambda spec: spec["containers"][0].__setitem__("image", "busybox:1.36"))), refused, table=ROLLOUT)
case(S, "running as root on the way", 1, "image, command or another security setting was changed",
     state(deploy(LOCAL, edit=lambda spec: spec["securityContext"].__setitem__("runAsUser", 0))), refused, table=ROLLOUT)
case(S, "capabilities back", 1, "image, command or another security setting was changed",
     state(deploy(LOCAL, edit=lambda spec: spec["containers"][0]["securityContext"].pop("capabilities"))), refused, table=ROLLOUT)
case(S, "a sidecar added", 1, "image, command or another security setting was changed",
     state(deploy(LOCAL, edit=lambda spec: spec["containers"].append({"name": "x", "image": "busybox:1.36"}))), refused, table=ROLLOUT)
case(S, "the Deployment recreated", 1, "is not the one that was deployed", state(deploy(LOCAL, nonce=False)), refused, table=ROLLOUT)
case(S, "scaled to two", 1, "was scaled to 2 replicas", state(deploy(LOCAL, replicas=2), pods=("a", "b")), refused, table=ROLLOUT)
case(S, "the container is never created", 1, "phoenix-importer is not running", state(deploy(LOCAL)), refused, table="rollout status*\t!1\n")
case(S, "the profile is named and the call still goes through", 1, "is not refused the chmod; its latest line: phoenix-importer: chmod allowed",
     state(deploy(LOCAL)), allowed, table=ROLLOUT)
case(S, "the old pod is still terminating beside the new one", 0, "PASS",
     state(deploy(LOCAL), terminating=("phoenix-importer-old",)), refused, table=ROLLOUT)
sys.exit(summary())

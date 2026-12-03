import hashlib
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/workloads/debug-a-pod"
POD_NAME = "phoenix-worker-6f9c8b7d4-abcde"
POD_UID = "11111111-2222-3333-4444-555555555555"


def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()


FLAG = "sev{%s}" % sha("%s:%s" % (NONCE, S))[:16]
WRONG_FLAG = "sev{0000000000000000}"
INSTANCE = sha("%s:instance" % NONCE)[:32]
POD_MARK = sha("%s:pod:%s" % (NONCE, POD_UID))[:32]


def deploy(instance=INSTANCE, pod_mark=POD_MARK, generation=2, replicas=1):
    ann = {}
    if instance is not None:
        ann["ledger.internal/instance"] = instance
    if pod_mark is not None:
        ann["ledger.internal/pod"] = pod_mark
    return {
        "metadata": meta("phoenix-worker", "ledger", nonce=False, generation=generation, annotations=ann),
        "spec": {"replicas": replicas},
        "status": {"replicas": replicas, "availableReplicas": replicas},
    }


def worker_pod(name=POD_NAME, uid=POD_UID, phase="Running", deleting=False, ready=True, restarts=0, ephem=("debugger-xyz",)):
    m = meta(name, "ledger", nonce=False, labels={"app": "phoenix-worker"}, uid=uid)
    if deleting:
        m["deletionTimestamp"] = "2026-12-03T12:00:00Z"
    spec = {
        "containers": [{"name": "worker", "image": "registry.k8s.io/pause:3.10"}],
    }
    if ephem:
        spec["ephemeralContainers"] = [{"name": n, "image": "quay.io/curl/curl:8.22.0", "targetContainerName": "worker"} for n in ephem]
    return {
        "metadata": m,
        "spec": spec,
        "status": {
            "phase": phase,
            "containerStatuses": [{"name": "worker", "ready": ready, "restartCount": restarts}],
        },
    }


solved = {
    ("ledger", "deployments", "phoenix-worker"): deploy(),
    ("ledger", "pods", POD_NAME): worker_pod(),
}


def env(flag=FLAG):
    e = {"SEV_SCENARIO_ID": S}
    if flag is not None:
        e["SEV_FLAG"] = flag
    return e


case(S, "the reference solution", 0, "PASS: startup receipt recovered", solved, {}, env=env())
case(S, "two ephemeral debug containers attached during investigation", 0, "PASS",
     changed(solved, {"ledger/pods/" + POD_NAME: worker_pod(ephem=("debugger-1", "debugger-2"))}), {}, env=env())
case(S, "the start state (no flag, no ephemeral container, no spoiler)", 1, "no flag submitted yet",
     changed(solved, {"ledger/pods/" + POD_NAME: worker_pod(ephem=())}), {},
     env=env(""), not_text=["no ephemeral debug container"])
case(S, "wrong flag from another session (no spoiler)", 1, "that is not the receipt written at startup",
     changed(solved, {"ledger/pods/" + POD_NAME: worker_pod(ephem=())}), {},
     env=env(WRONG_FLAG), not_text=["no ephemeral debug container"])
case(S, "right flag without attaching an ephemeral container", 1, "no ephemeral debug container was attached",
     changed(solved, {"ledger/pods/" + POD_NAME: worker_pod(ephem=())}), {}, env=env())
case(S, "unlabelled copy pod left behind (--copy-to)", 1, "extra pod(s) left in ledger (phoenix-worker-copy)",
     changed(solved, {"ledger/pods/phoenix-worker-copy": {"metadata": meta("phoenix-worker-copy", "ledger", nonce=False)}}), {}, env=env())
case(S, "Deployment edited (generation 3)", 1, "was edited after it was deployed (generation 3)",
     changed(solved, {"ledger/deployments/phoenix-worker": deploy(generation=3)}), {}, env=env())
case(S, "Deployment recreated (wrong instance mark)", 1, "is not the one that was deployed",
     changed(solved, {"ledger/deployments/phoenix-worker": deploy(instance="wrong")}), {}, env=env())
case(S, "Deployment missing", 1, "is not the one that was deployed",
     changed(solved, {"ledger/deployments/phoenix-worker": None}), {}, env=env())
case(S, "Deployment scaled to 2", 1, "has 2 replicas; it was deployed with 1",
     changed(solved, {"ledger/deployments/phoenix-worker": deploy(replicas=2)}), {}, env=env())
case(S, "original pod deleted and replaced (different UID)", 1, "is not the original phoenix-worker pod",
     changed(solved, {"ledger/pods/" + POD_NAME: worker_pod(uid="99999999-9999-9999-9999-999999999999")}), {}, env=env())
case(S, "copied pod left behind (--copy-to)", 1, "expected 1 phoenix-worker pod in ledger, found 2",
     changed(solved, {"ledger/pods/phoenix-worker-copy": worker_pod(name="phoenix-worker-copy", uid="aaaaaaaa")}), {}, env=env())
case(S, "pod deleted (0 pods)", 1, "expected 1 phoenix-worker pod in ledger, found 0",
     changed(solved, {"ledger/pods/" + POD_NAME: None}), {}, env=env())
case(S, "pod is Terminating", 1, "is not running intact (phase: Running, terminating)",
     changed(solved, {"ledger/pods/" + POD_NAME: worker_pod(deleting=True)}), {}, env=env())
case(S, "pod is Pending", 1, "is not running intact (phase: Pending)",
     changed(solved, {"ledger/pods/" + POD_NAME: worker_pod(phase="Pending")}), {}, env=env())
case(S, "worker container restarted", 1, "restarted (1 times); it must stay at 0 restarts",
     changed(solved, {"ledger/pods/" + POD_NAME: worker_pod(restarts=1)}), {}, env=env())
case(S, "worker container not ready", 1, "container worker in pod " + POD_NAME + " is not ready",
     changed(solved, {"ledger/pods/" + POD_NAME: worker_pod(ready=False)}), {}, env=env())
case(S, "bootstrap Secret recreated", 1, "Secret ledger-bootstrap exists in ledger",
     changed(solved, {"ledger/secrets/ledger-bootstrap": {"metadata": meta("ledger-bootstrap", "ledger", nonce=False)}}), {}, env=env())

sys.exit(summary())

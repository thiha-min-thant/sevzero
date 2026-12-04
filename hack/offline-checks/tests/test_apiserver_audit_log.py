import hashlib
import json
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/security/apiserver-audit-log"
NODE = "kind-control-plane"
APISERVER = "kube-apiserver-" + NODE
READER_POD = "wren-log-reader-abcde"
SEC_UID = "audit-sec-uid-3333"
STARTED = "2026-12-04T12:20:00Z"


def sha256(text):
    return hashlib.sha256(text.encode()).hexdigest()


BASE_CMD = [
    "kube-apiserver",
    "--audit-policy-file=/etc/kubernetes/audit/policy.yaml",
    "--audit-log-path=/var/log/kubernetes/audit/audit.log",
    "--audit-log-maxage=30",
    "--audit-log-maxbackup=10",
    "--audit-log-maxsize=100",
    "--authorization-mode=Node,RBAC",
]


def apiserver_pod(cmd=None, mounts=None, ready=True, wait_reason="", started=STARTED):
    cs = {"name": "kube-apiserver", "ready": ready}
    if wait_reason:
        cs["state"] = {"waiting": {"reason": wait_reason}}
    else:
        cs["state"] = {"running": {"startedAt": started}}
    return {
        "metadata": meta(APISERVER, "kube-system", nonce=False, labels={"component": "kube-apiserver"}),
        "spec": {
            "containers": [{
                "name": "kube-apiserver",
                "command": list(cmd if cmd is not None else BASE_CMD),
                "volumeMounts": [{"mountPath": m} for m in (
                    mounts if mounts is not None else ["/etc/kubernetes/pki", "/etc/kubernetes/audit", "/var/log/kubernetes/audit"]
                )],
            }],
        },
        "status": {"containerStatuses": [cs]},
    }


def ev(level, resource, name=None, ns="ledger", ts="2026-12-04T12:20:10.123456Z",
       user="system:serviceaccount:ledger:wren-probe", stage="ResponseComplete", resp_obj=None):
    oref = {"resource": resource, "namespace": ns, "apiVersion": "v1"}
    if name:
        oref["name"] = name
    obj = {
        "kind": "Event",
        "apiVersion": "audit.k8s.io/v1",
        "level": level,
        "auditID": "a1b2c3",
        "stage": stage,
        "user": {"username": user},
        "objectRef": oref,
        "requestReceivedTimestamp": ts,
        "stageTimestamp": ts,
    }
    if resp_obj is not None:
        obj["responseObject"] = resp_obj
    return json.dumps(obj, separators=(",", ":"))


GOOD_SEC_EV = ev(
    "RequestResponse", "secrets", name="ledger-audit-target",
    resp_obj={
        "kind": "Secret",
        "apiVersion": "v1",
        "metadata": {
            "name": "ledger-audit-target",
            "namespace": "ledger",
            "uid": SEC_UID,
            "annotations": {"ledger.internal/instance": NONCE},
        },
        "data": {"token": "dGVzdA=="},
    },
)
GOOD_POD_EV = ev("Metadata", "pods")
BAD_CM_EV = ev("Metadata", "configmaps", name="ledger-info")


def make_table(audit_lines, apiservers="kube-system/" + APISERVER):
    joined = "\\n".join(audit_lines) if isinstance(audit_lines, list) else audit_lines
    return (
        "get pods -A -l component=kube-apiserver*\t%s\n"
        "exec %s -- tail -n 1000 /audit/audit.log\t%s\n"
    ) % (apiservers, READER_POD, joined)


BASE = {
    ("_", "nodes", NODE): {"metadata": meta(NODE, nonce=False)},
    ("_", "namespaces", "ledger"): {
        "metadata": meta("ledger", annotations={"ledger.internal/secret-uid": sha256(NONCE + ":" + SEC_UID)}),
    },
    ("_", "namespaces", "wren"): {
        "metadata": {
            **meta("wren", labels={"ledger.internal/platform": "wren"}),
            "creationTimestamp": "2026-12-04T12:00:00Z",
        },
    },
    ("kube-system", "pods", APISERVER): apiserver_pod(),
    ("ledger", "deployments", "wren-probe"): {
        "metadata": {
            **meta("wren-probe", "ledger", generation=2),
            "creationTimestamp": "2026-12-04T12:00:05Z",
        },
        "spec": {"replicas": 1},
        "status": {"availableReplicas": 1},
    },
    ("wren", "deployments", "wren-log-reader"): {
        "metadata": meta("wren-log-reader", "wren", generation=2),
        "spec": {"replicas": 1},
        "status": {"availableReplicas": 1},
    },
    ("wren", "pods", READER_POD): {
        "metadata": {
            **meta(READER_POD, "wren", nonce=False, labels={"app": "wren-log-reader"}),
            "ownerReferences": [{"controller": True, "kind": "ReplicaSet", "name": "wren-log-reader-7f8b9"}],
        },
        "status": {"phase": "Running"},
    },
    ("ledger", "secrets", "ledger-audit-target"): {
        "metadata": meta("ledger-audit-target", "ledger", uid=SEC_UID),
    },
    ("ledger", "configmaps", "ledger-info"): {
        "metadata": meta("ledger-info", "ledger"),
    },
}

GOOD_TABLE = make_table([GOOD_SEC_EV, GOOD_POD_EV])

# Positive cases
case(S, "reference solution", 0, "PASS:", BASE, {}, table=GOOD_TABLE)
case(S, "RequestReceived + ResponseComplete both present for secrets", 0, "PASS:", BASE, {},
     table=make_table([
         ev("RequestResponse", "secrets", name="ledger-audit-target", stage="RequestReceived"),
         GOOD_SEC_EV,
         GOOD_POD_EV,
     ]))
case(S, "old pre-restart configmaps mistake ignored after apiserver reload", 0, "PASS:", BASE, {},
     table=make_table([
         ev("Metadata", "configmaps", name="ledger-info", ts="2026-12-04T12:19:50.000000Z"),
         GOOD_SEC_EV,
         GOOD_POD_EV,
     ]))
case(S, "unrelated kube-system configmap audit events do not fail ledger check", 0, "PASS:", BASE, {},
     table=make_table([
         ev("Metadata", "configmaps", name="coredns", ns="kube-system", user="system:kube-controller-manager"),
         GOOD_SEC_EV,
         GOOD_POD_EV,
     ]))

# Start state: no audit flags, no mounts, no audit.log
start_cmd = ["kube-apiserver", "--authorization-mode=Node,RBAC"]
case(S, "start state (no audit flags, no audit.log)", 1,
     ["--audit-policy-file=/etc/kubernetes/audit/policy.yaml",
      "--audit-log-path=/var/log/kubernetes/audit/audit.log",
      "--audit-log-maxage=30",
      "--audit-log-maxbackup=10",
      "--audit-log-maxsize=100",
      "does not mount /etc/kubernetes/audit",
      "does not mount /var/log/kubernetes/audit",
      "does not exist or is empty"],
     changed(BASE, {"kube-system/pods/" + APISERVER: apiserver_pod(cmd=start_cmd, mounts=["/etc/kubernetes/pki"])}),
     {}, table=make_table("!1"))

# Shortcuts and policy mistakes
case(S, "shortcut: secrets logged at Metadata instead of RequestResponse", 1,
     "Secret ledger-audit-target in ledger were logged at the wrong level",
     BASE, {}, table=make_table([
         ev("Metadata", "secrets", name="ledger-audit-target"),
         GOOD_POD_EV,
     ]))
case(S, "shortcut: secrets logged at Request (no responseObject)", 1,
     "Secret ledger-audit-target in ledger were logged at the wrong level",
     BASE, {}, table=make_table([
         ev("Request", "secrets", name="ledger-audit-target"),
         GOOD_POD_EV,
     ]))
case(S, "shortcut: pods logged at RequestResponse instead of Metadata", 1,
     "audit events for pods in ledger were logged above Metadata",
     BASE, {}, table=make_table([
         GOOD_SEC_EV,
         ev("RequestResponse", "pods", resp_obj={"kind": "PodList"}),
     ]))
case(S, "shortcut: configmaps logged instead of level None", 1,
     "audit event(s) for configmaps in ledger; configmaps in ledger must be suppressed with level: None",
     BASE, {}, table=make_table([GOOD_SEC_EV, GOOD_POD_EV, BAD_CM_EV]))
case(S, "shortcut: forged secret event missing session nonce/UID", 1,
     "no RequestResponse audit event with responseObject found",
     BASE, {}, table=make_table([
         ev("RequestResponse", "secrets", name="ledger-audit-target", resp_obj={"kind": "Secret", "metadata": {"name": "ledger-audit-target"}}),
         GOOD_POD_EV,
     ]))
case(S, "shortcut: missing --audit-log-maxage=30", 1,
     "missing required flag --audit-log-maxage=30",
     changed(BASE, {"kube-system/pods/" + APISERVER: apiserver_pod(cmd=[c for c in BASE_CMD if c != "--audit-log-maxage=30"])}),
     {}, table=GOOD_TABLE)
case(S, "shortcut: wrong --audit-log-maxbackup=5", 1,
     "missing required flag --audit-log-maxbackup=10",
     changed(BASE, {"kube-system/pods/" + APISERVER: apiserver_pod(cmd=[c.replace("maxbackup=10", "maxbackup=5") for c in BASE_CMD])}),
     {}, table=GOOD_TABLE)
case(S, "shortcut: wrong --audit-log-maxsize=50", 1,
     "missing required flag --audit-log-maxsize=100",
     changed(BASE, {"kube-system/pods/" + APISERVER: apiserver_pod(cmd=[c.replace("maxsize=100", "maxsize=50") for c in BASE_CMD])}),
     {}, table=GOOD_TABLE)
case(S, "shortcut: wren-probe edited (generation 3)", 1,
     "Deployment wren-probe in ledger was edited",
     changed(BASE, {"ledger/deployments/wren-probe": {
         "metadata": meta("wren-probe", "ledger", generation=3),
         "spec": {"replicas": 1},
         "status": {"availableReplicas": 1},
     }}), {}, table=GOOD_TABLE)
case(S, "shortcut: wren-log-reader edited (generation 3)", 1,
     "Deployment wren-log-reader in wren was edited",
     changed(BASE, {"wren/deployments/wren-log-reader": {
         "metadata": meta("wren-log-reader", "wren", generation=3),
         "spec": {"replicas": 1},
         "status": {"availableReplicas": 1},
     }}), {}, table=GOOD_TABLE)
case(S, "shortcut: hand-made fake wren-log-reader pod added alongside real one", 1,
     "expected exactly 1 running wren-log-reader pod in wren (found 2)",
     changed(BASE, {"wren/pods/a-fake-reader": {
         "metadata": meta("a-fake-reader", "wren", nonce=False, labels={"app": "wren-log-reader"}),
         "status": {"phase": "Running"},
     }}), {}, table=GOOD_TABLE)
case(S, "shortcut: namespace wren recreated after wren-probe", 1,
     "namespace wren was recreated after wren-probe was deployed",
     changed(BASE, {"_/namespaces/wren": {
         "metadata": {
             **meta("wren", labels={"ledger.internal/platform": "wren"}),
             "creationTimestamp": "2026-12-04T12:10:00Z",
         },
     }}), {}, table=GOOD_TABLE)

sys.exit(summary())

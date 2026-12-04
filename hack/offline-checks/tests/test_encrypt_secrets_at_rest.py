import base64
import hashlib
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/security/encrypt-secrets-at-rest"
NODE = "kind-control-plane"
ETCD = "etcd-" + NODE
APISERVER = "kube-apiserver-" + NODE
ETCD_UID = "etcd-uid-1111"
SEC_UID = "sec-uid-2222"


def sha256(text):
    return hashlib.sha256(text.encode()).hexdigest()


DB_PASS = "ledger-db-" + sha256(NONCE + ":db-password")[:16]
DB_PASS_B64 = base64.b64encode(DB_PASS.encode()).decode()

BASE_CMD = [
    "kube-apiserver",
    "--encryption-provider-config=/etc/kubernetes/enc/encryption-config.yaml",
    "--authorization-mode=Node,RBAC",
    "--enable-admission-plugins=NodeRestriction",
]


def apiserver_pod(cmd=None, mounts=None, ready=True, wait_reason=""):
    cs = {"name": "kube-apiserver", "ready": ready}
    if wait_reason:
        cs["state"] = {"waiting": {"reason": wait_reason}}
    return {
        "metadata": meta(APISERVER, "kube-system", nonce=False, labels={"component": "kube-apiserver"}),
        "spec": {
            "containers": [{
                "name": "kube-apiserver",
                "command": list(cmd if cmd is not None else BASE_CMD),
                "volumeMounts": [{"mountPath": m} for m in (mounts if mounts is not None else ["/etc/kubernetes/pki", "/etc/kubernetes/enc"])],
            }],
        },
        "status": {"containerStatuses": [cs]},
    }


def make_table(etcd_val="k8s:enc:aescbc:v1:key1:0123456789abcdef0123456789abcdef", apiservers="kube-system/" + APISERVER):
    return (
        "get pods -A -l component=kube-apiserver*\t%s\n"
        "exec %s -- etcdctl*\t%s\n"
    ) % (apiservers, ETCD, etcd_val)


BASE = {
    ("_", "nodes", NODE): {"metadata": meta(NODE, nonce=False)},
    ("_", "namespaces", "ledger"): {
        "metadata": meta("ledger", annotations={
            "ledger.internal/etcd": ETCD_UID + "/0",
            "ledger.internal/secret-uid": sha256(NONCE + ":" + SEC_UID),
        }),
    },
    ("kube-system", "pods", ETCD): {
        "metadata": meta(ETCD, "kube-system", nonce=False, uid=ETCD_UID),
        "status": {"containerStatuses": [{"name": "etcd", "ready": True, "restartCount": 0}]},
    },
    ("kube-system", "pods", APISERVER): apiserver_pod(),
    ("ledger", "deployments", "phoenix-api"): {
        "metadata": meta("phoenix-api", "ledger", generation=2),
        "spec": {"replicas": 1},
        "status": {"availableReplicas": 1},
    },
    ("ledger", "services", "phoenix-api"): {
        "metadata": meta("phoenix-api", "ledger"),
    },
    ("ledger", "secrets", "ledger-db-creds"): {
        "metadata": meta("ledger-db-creds", "ledger", uid=SEC_UID),
        "data": {"password": DB_PASS_B64},
    },
}

GOOD_TABLE = make_table()

# Positive cases
case(S, "reference solution (aescbc)", 0, "PASS:", BASE, {}, table=GOOD_TABLE)
case(S, "secretbox provider accepted", 0, "PASS:", BASE, {},
     table=make_table(etcd_val="k8s:enc:secretbox:v1:sbkey1:abcdef0123456789abcdef0123456789"))
case(S, "file mount path accepted", 0, "PASS:",
     changed(BASE, {"kube-system/pods/" + APISERVER: apiserver_pod(mounts=["/etc/kubernetes/pki", "/etc/kubernetes/enc/encryption-config.yaml"])}),
     {}, table=GOOD_TABLE)

# Start state: no flag, no mount, plaintext secret in etcd
start_cmd = [c for c in BASE_CMD if not c.startswith("--encryption-provider-config")]
case(S, "start state (plaintext in etcd, flag missing)", 1,
     ["does not set --encryption-provider-config",
      "does not mount /etc/kubernetes/enc",
      "still stored unencrypted in etcd",
      "clear-text password bytes"],
     changed(BASE, {"kube-system/pods/" + APISERVER: apiserver_pod(cmd=start_cmd, mounts=["/etc/kubernetes/pki"])}),
     {}, table=make_table(etcd_val="k8sv1Secretledger-db-credsOpaque" + DB_PASS))

# Shortcuts and error states
case(S, "shortcut: encryption configured but Secret not re-encrypted", 1,
     ["still stored unencrypted in etcd", "clear-text password bytes"],
     BASE, {}, table=make_table(etcd_val="k8sv1Secretledger-db-credsOpaque" + DB_PASS))
case(S, "shortcut: unaccepted provider (aesgcm)", 1,
     "unaccepted encryption provider",
     BASE, {}, table=make_table(etcd_val="k8s:enc:aesgcm:v1:key1:0123456789abcdef0123456789abcdef"))
case(S, "shortcut: wrong encryption-provider-config path", 1,
     "sets --encryption-provider-config to another path",
     changed(BASE, {"kube-system/pods/" + APISERVER: apiserver_pod(cmd=["kube-apiserver", "--encryption-provider-config=/tmp/enc.yaml"])}),
     {}, table=GOOD_TABLE)
case(S, "shortcut: Secret deleted and recreated (UID changed)", 1,
     "deleted and recreated (UID changed)",
     changed(BASE, {"ledger/secrets/ledger-db-creds": {
         "metadata": meta("ledger-db-creds", "ledger", uid="new-uid-9999"),
         "data": {"password": DB_PASS_B64},
     }}), {}, table=GOOD_TABLE)
case(S, "shortcut: Secret password modified", 1,
     "no longer decodes to the original password value",
     changed(BASE, {"ledger/secrets/ledger-db-creds": {
         "metadata": meta("ledger-db-creds", "ledger", uid=SEC_UID),
         "data": {"password": base64.b64encode(b"wrong-pass").decode()},
     }}), {}, table=GOOD_TABLE)
case(S, "shortcut: Secret missing/unreadable via API (missing identity fallback)", 1,
     "missing or unreadable through the API server",
     changed(BASE, {"ledger/secrets/ledger-db-creds": None}),
     {}, table=GOOD_TABLE)
case(S, "shortcut: Secret lost nonce annotation", 1,
     "lost its instance annotation",
     changed(BASE, {"ledger/secrets/ledger-db-creds": {
         "metadata": meta("ledger-db-creds", "ledger", nonce=False, uid=SEC_UID),
         "data": {"password": DB_PASS_B64},
     }}), {}, table=GOOD_TABLE)
case(S, "shortcut: etcd restarted (restartCount=1)", 1,
     "etcd Pod " + ETCD + " was restarted or replaced",
     changed(BASE, {"kube-system/pods/" + ETCD: {
         "metadata": meta(ETCD, "kube-system", nonce=False, uid=ETCD_UID),
         "status": {"containerStatuses": [{"name": "etcd", "ready": True, "restartCount": 1}]},
     }}), {}, table=GOOD_TABLE)
case(S, "shortcut: phoenix-api edited (generation 3)", 1,
     "Deployment phoenix-api in ledger was edited",
     changed(BASE, {"ledger/deployments/phoenix-api": {
         "metadata": meta("phoenix-api", "ledger", generation=3),
         "spec": {"replicas": 1},
         "status": {"availableReplicas": 1},
     }}), {}, table=GOOD_TABLE)
case(S, "shortcut: kube-apiserver CrashLoopBackOff", 1,
     "is in CrashLoopBackOff",
     changed(BASE, {"kube-system/pods/" + APISERVER: apiserver_pod(ready=False, wait_reason="CrashLoopBackOff")}),
     {}, table=GOOD_TABLE)
case(S, "shortcut: etcdctl read fails", 1,
     "could not read /registry/secrets/ledger/ledger-db-creds from etcd",
     BASE, {}, table=make_table(etcd_val="!1"))
case(S, "shortcut: namespace ledger recreated", 1,
     "namespace ledger is not the one that was there",
     changed(BASE, {"_/namespaces/ledger": {"metadata": meta("ledger", nonce=False)}}),
     {}, table=GOOD_TABLE)

sys.exit(summary())

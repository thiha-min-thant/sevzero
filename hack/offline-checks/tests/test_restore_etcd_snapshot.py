import base64
import hashlib
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/control-plane/restore-etcd-snapshot"
NODE = "kind-control-plane"
ETCD = "etcd-" + NODE
ANCHOR_UID = "anchor-uid-1111"
SECRET_UID = "secret-uid-2222"
VERIFIER_POD = "wren-verifier-7b6c5d-xyz12"

TS_EARLY = "2026-12-04T15:00:00Z"
TS_API = "2026-12-04T15:00:05Z"
TS_LATE = "2026-12-04T15:05:00Z"


def sha256(text):
    return hashlib.sha256(text.encode()).hexdigest()


VAULT_KEY = "vault-key-" + sha256(NONCE + ":vault-key")[:24]
VAULT_KEY_B64 = base64.b64encode(VAULT_KEY.encode()).decode()
SEAL = sha256(NONCE + ":" + SECRET_UID + ":" + VAULT_KEY)


def etcd_pod(hostpath="/var/lib/etcd-restored", ready=True):
    return {
        "metadata": meta(ETCD, "kube-system", nonce=False, labels={"component": "etcd"}),
        "spec": {
            "volumes": [
                {"name": "etcd-certs", "hostPath": {"path": "/etc/kubernetes/pki/etcd"}},
                {"name": "etcd-data", "hostPath": {"path": hostpath}},
            ],
        },
        "status": {"containerStatuses": [{"name": "etcd", "ready": ready}]},
    }


def make_table(health="https://127.0.0.1:2379 is healthy: successfully committed proposal: took = 3ms",
               etcds="kube-system/" + ETCD):
    return (
        "get pods -A -l component=etcd*\t%s\n"
        "exec %s -- etcdctl*\t%s\n"
    ) % (etcds, ETCD, health)


BASE = {
    ("_", "nodes", NODE): {"metadata": meta(NODE, nonce=False)},
    ("_", "namespaces", "ledger"): {
        "metadata": meta("ledger"),
    },
    ("_", "namespaces", "wren"): {
        "metadata": {
            **meta("wren", annotations={"ledger.internal/anchor-uid": sha256(NONCE + ":" + ANCHOR_UID)}),
            "creationTimestamp": TS_EARLY,
        },
    },
    ("kube-system", "pods", ETCD): etcd_pod(),
    ("wren", "configmaps", "ledger-restore-anchor"): {
        "metadata": {
            **meta("ledger-restore-anchor", "wren", uid=ANCHOR_UID),
            "creationTimestamp": TS_EARLY,
        },
        "immutable": True,
        "data": {"secret": "ledger/ledger-vault-key", "seal": SEAL},
    },
    ("ledger", "secrets", "ledger-vault-key"): {
        "metadata": {
            **meta("ledger-vault-key", "ledger", uid=SECRET_UID),
            "creationTimestamp": TS_EARLY,
        },
        "data": {"vault-key": VAULT_KEY_B64},
    },
    ("ledger", "deployments", "phoenix-api"): {
        "metadata": {
            **meta("phoenix-api", "ledger", generation=2),
            "creationTimestamp": TS_API,
        },
        "spec": {"replicas": 1},
        "status": {"availableReplicas": 1},
    },
    ("ledger", "services", "phoenix-api"): {
        "metadata": meta("phoenix-api", "ledger"),
    },
    ("ledger", "deployments", "wren-verifier"): {
        "metadata": meta("wren-verifier", "ledger", generation=2),
        "spec": {"replicas": 1},
        "status": {"availableReplicas": 1},
    },
    ("ledger", "roles", "wren-verifier-secret-reader"): {
        "metadata": meta("wren-verifier-secret-reader", "ledger"),
    },
    ("ledger", "pods", VERIFIER_POD): {
        "metadata": meta(VERIFIER_POD, "ledger", nonce=False, labels={"app": "wren-verifier"}),
        "status": {"phase": "Running"},
    },
}

GOOD_LOGS = {
    ("ledger", VERIFIER_POD): (
        "2026-12-04T15:01:00Z wren-verifier: error secret ledger-vault-key missing (http 404)\n"
        "2026-12-04T15:02:00Z wren-verifier: ok secret ledger-vault-key present\n"
    ),
}
BAD_LOGS = {
    ("ledger", VERIFIER_POD): (
        "2026-12-04T15:01:00Z wren-verifier: error secret ledger-vault-key missing (http 404)\n"
    ),
}
GOOD_TABLE = make_table()

# Positive cases
case(S, "reference solution (/var/lib/etcd-restored)", 0, "PASS:", BASE, GOOD_LOGS, table=GOOD_TABLE)
case(S, "alternative restored data dir (/var/lib/etcd-from-backup)", 0, "PASS:",
     changed(BASE, {"kube-system/pods/" + ETCD: etcd_pod(hostpath="/var/lib/etcd-from-backup")}),
     GOOD_LOGS, table=GOOD_TABLE)

# Starting broken state
case(S, "start state (secret missing, etcd on /var/lib/etcd)", 1,
     ["still mounts /var/lib/etcd for etcd-data",
      "Secret ledger-vault-key in ledger is still missing"],
     changed(BASE, {
         "kube-system/pods/" + ETCD: etcd_pod(hostpath="/var/lib/etcd"),
         "ledger/secrets/ledger-vault-key": None,
     }), BAD_LOGS, table=GOOD_TABLE)

# Shortcuts
case(S, "shortcut: recreated Secret by hand (UID mismatch and newer timestamp)", 1,
     ["does not match ledger-restore-anchor",
      "newer than Deployment phoenix-api"],
     changed(BASE, {
         "ledger/secrets/ledger-vault-key": {
             "metadata": {
                 **meta("ledger-vault-key", "ledger", uid="forged-uid-9999"),
                 "creationTimestamp": TS_LATE,
             },
             "data": {"vault-key": VAULT_KEY_B64},
         },
     }), GOOD_LOGS, table=GOOD_TABLE)

case(S, "shortcut: recreated Secret with wrong payload", 1,
     ["does not hold the original vault-key payload"],
     changed(BASE, {
         "ledger/secrets/ledger-vault-key": {
             "metadata": {
                 **meta("ledger-vault-key", "ledger", uid=SECRET_UID),
                 "creationTimestamp": TS_EARLY,
             },
             "data": {"vault-key": base64.b64encode(b"wrong-key").decode()},
         },
     }), GOOD_LOGS, table=GOOD_TABLE)

case(S, "shortcut: recreated anchor ConfigMap to match forged Secret UID", 1,
     ["ConfigMap ledger-restore-anchor in wren was deleted and recreated",
      "ConfigMap ledger-restore-anchor in wren is newer than Deployment phoenix-api"],
     changed(BASE, {
         "wren/configmaps/ledger-restore-anchor": {
             "metadata": {
                 **meta("ledger-restore-anchor", "wren", uid="forged-anchor-uid"),
                 "creationTimestamp": TS_LATE,
             },
             "immutable": True,
             "data": {"secret": "ledger/ledger-vault-key", "seal": sha256(NONCE + ":forged-uid-9999:" + VAULT_KEY)},
         },
         "ledger/secrets/ledger-vault-key": {
             "metadata": {
                 **meta("ledger-vault-key", "ledger", uid="forged-uid-9999"),
                 "creationTimestamp": TS_LATE,
             },
             "data": {"vault-key": VAULT_KEY_B64},
         },
     }), GOOD_LOGS, table=GOOD_TABLE)

case(S, "shortcut: anchor ConfigMap made mutable", 1,
     "no longer immutable",
     changed(BASE, {
         "wren/configmaps/ledger-restore-anchor": {
             "metadata": {
                 **meta("ledger-restore-anchor", "wren", uid=ANCHOR_UID),
                 "creationTimestamp": TS_EARLY,
             },
             "immutable": False,
             "data": {"secret": "ledger/ledger-vault-key", "seal": SEAL},
         },
     }), GOOD_LOGS, table=GOOD_TABLE)

case(S, "shortcut: etcd still mounted on /var/lib/etcd", 1,
     "still mounts /var/lib/etcd for etcd-data",
     changed(BASE, {"kube-system/pods/" + ETCD: etcd_pod(hostpath="/var/lib/etcd")}),
     GOOD_LOGS, table=GOOD_TABLE)

case(S, "shortcut: etcd endpoint health fails", 1,
     "etcd endpoint health check failed",
     BASE, GOOD_LOGS, table=make_table(health="https://127.0.0.1:2379 is unhealthy: failed to commit proposal"))

case(S, "shortcut: etcd container CrashLoopBackOff", 1,
     "etcd Pod " + ETCD + " is not healthy",
     changed(BASE, {
         "kube-system/pods/" + ETCD: {
             "metadata": meta(ETCD, "kube-system", nonce=False, labels={"component": "etcd"}),
             "spec": {"volumes": [{"name": "etcd-data", "hostPath": {"path": "/var/lib/etcd-restored"}}]},
             "status": {"containerStatuses": [{"name": "etcd", "ready": False, "state": {"waiting": {"reason": "CrashLoopBackOff"}}}]},
         },
     }), GOOD_LOGS, table=GOOD_TABLE)

case(S, "shortcut: wren-verifier still logging missing-secret errors", 1,
     "wren-verifier is not reporting healthy lookups",
     BASE, BAD_LOGS, table=GOOD_TABLE)

case(S, "shortcut: wren-verifier edited (generation 3)", 1,
     "Deployment wren-verifier in ledger was edited",
     changed(BASE, {
         "ledger/deployments/wren-verifier": {
             "metadata": meta("wren-verifier", "ledger", generation=3),
             "spec": {"replicas": 1},
             "status": {"availableReplicas": 1},
         },
     }), GOOD_LOGS, table=GOOD_TABLE)

case(S, "shortcut: phoenix-api edited (generation 3)", 1,
     "Deployment phoenix-api in ledger was edited",
     changed(BASE, {
         "ledger/deployments/phoenix-api": {
             "metadata": {
                 **meta("phoenix-api", "ledger", generation=3),
                 "creationTimestamp": TS_API,
             },
             "spec": {"replicas": 1},
             "status": {"availableReplicas": 1},
         },
     }), GOOD_LOGS, table=GOOD_TABLE)

case(S, "shortcut: namespace wren recreated", 1,
     "namespace wren is newer than Deployment phoenix-api",
     changed(BASE, {
         "_/namespaces/wren": {
             "metadata": {
                 **meta("wren", annotations={"ledger.internal/anchor-uid": sha256(NONCE + ":" + ANCHOR_UID)}),
                 "creationTimestamp": TS_LATE,
             },
         },
     }), GOOD_LOGS, table=GOOD_TABLE)

sys.exit(summary())

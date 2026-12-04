import hashlib
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/storage/expand-a-claim"
SC_UID = "sc-uid-1111"
PVC_UID = "pvc-uid-2222"
PV_NAME = "pvc-pvc-uid-2222"
POD_NAME = "phoenix-writer-7c8d9f-abcde"


def sha256(text):
    return hashlib.sha256(text.encode()).hexdigest()


SEQ_MARKER = "seq-" + sha256(NONCE + ":ledger-seq")[:16]


def make_table(seq=SEQ_MARKER):
    return "exec %s -- cat /data/ledger.seq\t%s\n" % (POD_NAME, seq)


BASE = {
    ("_", "namespaces", "ledger"): {
        "metadata": meta("ledger", annotations={
            "ledger.internal/sc-uid": sha256(NONCE + ":" + SC_UID),
            "ledger.internal/pvc-uid": sha256(NONCE + ":" + PVC_UID),
            "ledger.internal/pv-name": sha256(NONCE + ":" + PV_NAME),
        }),
    },
    ("_", "csidrivers", "hostpath.csi.k8s.io"): {
        "metadata": meta("hostpath.csi.k8s.io"),
    },
    ("kube-system", "statefulsets", "csi-hostpathplugin"): {
        "metadata": meta("csi-hostpathplugin", "kube-system"),
        "spec": {"replicas": 1},
        "status": {"readyReplicas": 1},
    },
    ("_", "storageclasses", "standard"): {
        "metadata": meta("standard", annotations={
            "storageclass.kubernetes.io/is-default-class": "true",
        }),
        "provisioner": "rancher.io/local-path",
        "reclaimPolicy": "Delete",
        "volumeBindingMode": "WaitForFirstConsumer",
    },
    ("_", "storageclasses", "ledger-csi"): {
        "metadata": meta("ledger-csi", uid=SC_UID),
        "provisioner": "hostpath.csi.k8s.io",
        "allowVolumeExpansion": True,
        "reclaimPolicy": "Delete",
        "volumeBindingMode": "Immediate",
    },
    ("ledger", "persistentvolumeclaims", "phoenix-ledger-data"): {
        "metadata": meta("phoenix-ledger-data", "ledger", uid=PVC_UID),
        "spec": {
            "storageClassName": "ledger-csi",
            "accessModes": ["ReadWriteOnce"],
            "resources": {"requests": {"storage": "5Gi"}},
            "volumeName": PV_NAME,
        },
        "status": {
            "phase": "Bound",
            "capacity": {"storage": "5Gi"},
        },
    },
    ("_", "persistentvolumes", PV_NAME): {
        "metadata": meta(PV_NAME, nonce=False),
        "spec": {
            "storageClassName": "ledger-csi",
            "capacity": {"storage": "5Gi"},
            "csi": {"driver": "hostpath.csi.k8s.io"},
        },
    },
    ("ledger", "deployments", "phoenix-writer"): {
        "metadata": meta("phoenix-writer", "ledger", generation=2),
        "spec": {"replicas": 1},
        "status": {"replicas": 1, "updatedReplicas": 1, "availableReplicas": 1},
    },
    ("ledger", "pods", POD_NAME): {
        "metadata": meta(POD_NAME, "ledger", nonce=False, labels={"app": "phoenix-writer"}),
        "status": {"phase": "Running"},
    },
}

GOOD_TABLE = make_table()

# Positive case
case(S, "reference solution", 0, "PASS:", BASE, {}, table=GOOD_TABLE)

# Starting state
case(S, "start state (expansion disabled, 1Gi claim and PV)", 1,
     ["allowVolumeExpansion=false",
      "requests 1Gi",
      "status.capacity.storage=1Gi",
      "spec.capacity.storage=1Gi"],
     changed(BASE, {
         "_/storageclasses/ledger-csi": {
             "metadata": meta("ledger-csi", uid=SC_UID),
             "provisioner": "hostpath.csi.k8s.io",
             "allowVolumeExpansion": False,
         },
         "ledger/persistentvolumeclaims/phoenix-ledger-data": {
             "metadata": meta("phoenix-ledger-data", "ledger", uid=PVC_UID),
             "spec": {
                 "storageClassName": "ledger-csi",
                 "resources": {"requests": {"storage": "1Gi"}},
                 "volumeName": PV_NAME,
             },
             "status": {"phase": "Bound", "capacity": {"storage": "1Gi"}},
         },
         "_/persistentvolumes/" + PV_NAME: {
             "metadata": meta(PV_NAME, nonce=False),
             "spec": {
                 "storageClassName": "ledger-csi",
                 "capacity": {"storage": "1Gi"},
                 "csi": {"driver": "hostpath.csi.k8s.io"},
             },
         },
     }), {}, table=GOOD_TABLE)

# Shortcuts
case(S, "shortcut: enabled expansion on StorageClass without resizing PVC", 1,
     ["requests 1Gi", "status.capacity.storage=1Gi"],
     changed(BASE, {
         "ledger/persistentvolumeclaims/phoenix-ledger-data": {
             "metadata": meta("phoenix-ledger-data", "ledger", uid=PVC_UID),
             "spec": {
                 "storageClassName": "ledger-csi",
                 "resources": {"requests": {"storage": "1Gi"}},
                 "volumeName": PV_NAME,
             },
             "status": {"phase": "Bound", "capacity": {"storage": "1Gi"}},
         },
     }), {}, table=GOOD_TABLE)

case(S, "shortcut: PVC request bumped to 5Gi but capacity still 1Gi", 1,
     "status.capacity.storage=1Gi",
     changed(BASE, {
         "ledger/persistentvolumeclaims/phoenix-ledger-data": {
             "metadata": meta("phoenix-ledger-data", "ledger", uid=PVC_UID),
             "spec": {
                 "storageClassName": "ledger-csi",
                 "resources": {"requests": {"storage": "5Gi"}},
                 "volumeName": PV_NAME,
             },
             "status": {"phase": "Bound", "capacity": {"storage": "1Gi"}},
         },
     }), {}, table=GOOD_TABLE)

case(S, "shortcut: PVC deleted and recreated at 5Gi (UID changed)", 1,
     "was deleted and recreated; expand the existing claim in place",
     changed(BASE, {
         "ledger/persistentvolumeclaims/phoenix-ledger-data": {
             "metadata": meta("phoenix-ledger-data", "ledger", uid="new-pvc-uid"),
             "spec": {
                 "storageClassName": "ledger-csi",
                 "resources": {"requests": {"storage": "5Gi"}},
                 "volumeName": PV_NAME,
             },
             "status": {"phase": "Bound", "capacity": {"storage": "5Gi"}},
         },
     }), {}, table=GOOD_TABLE)

case(S, "shortcut: StorageClass ledger-csi deleted and recreated (UID changed)", 1,
     "StorageClass ledger-csi was deleted and recreated",
     changed(BASE, {
         "_/storageclasses/ledger-csi": {
             "metadata": meta("ledger-csi", uid="new-sc-uid"),
             "provisioner": "hostpath.csi.k8s.io",
             "allowVolumeExpansion": True,
         },
     }), {}, table=GOOD_TABLE)

case(S, "shortcut: StorageClass ledger-csi marked as default", 1,
     "was marked as a default class",
     changed(BASE, {
         "_/storageclasses/ledger-csi": {
             "metadata": meta("ledger-csi", uid=SC_UID, annotations={
                 "storageclass.kubernetes.io/is-default-class": "true",
             }),
             "provisioner": "hostpath.csi.k8s.io",
             "allowVolumeExpansion": True,
         },
     }), {}, table=GOOD_TABLE)

case(S, "shortcut: PVC bound to a different PV", 1,
     "bound to a different PersistentVolume",
     changed(BASE, {
         "ledger/persistentvolumeclaims/phoenix-ledger-data": {
             "metadata": meta("phoenix-ledger-data", "ledger", uid=PVC_UID),
             "spec": {
                 "storageClassName": "ledger-csi",
                 "resources": {"requests": {"storage": "5Gi"}},
                 "volumeName": "pvc-other-volume",
             },
             "status": {"phase": "Bound", "capacity": {"storage": "5Gi"}},
         },
         "_/persistentvolumes/pvc-other-volume": {
             "metadata": meta("pvc-other-volume", nonce=False),
             "spec": {
                 "storageClassName": "ledger-csi",
                 "capacity": {"storage": "5Gi"},
                 "csi": {"driver": "hostpath.csi.k8s.io"},
             },
         },
     }), {}, table=GOOD_TABLE)

case(S, "shortcut: /data/ledger.seq lost or forged", 1,
     "does not hold the original sequence marker",
     BASE, {}, table=make_table(seq="seq-forged"))

case(S, "shortcut: Deployment phoenix-writer edited (generation 3)", 1,
     "Deployment phoenix-writer in ledger was edited",
     changed(BASE, {
         "ledger/deployments/phoenix-writer": {
             "metadata": meta("phoenix-writer", "ledger", generation=3),
             "spec": {"replicas": 1},
             "status": {"replicas": 1, "updatedReplicas": 1, "availableReplicas": 1},
         },
     }), {}, table=GOOD_TABLE)

case(S, "shortcut: CSI StatefulSet scaled to 0", 1,
     "StatefulSet csi-hostpathplugin in kube-system is not intact and ready",
     changed(BASE, {
         "kube-system/statefulsets/csi-hostpathplugin": {
             "metadata": meta("csi-hostpathplugin", "kube-system"),
             "spec": {"replicas": 0},
             "status": {"readyReplicas": 0},
         },
     }), {}, table=GOOD_TABLE)

case(S, "shortcut: CSIDriver deleted", 1,
     "CSIDriver hostpath.csi.k8s.io was removed or replaced",
     changed(BASE, {"_/csidrivers/hostpath.csi.k8s.io": None}), {}, table=GOOD_TABLE)

case(S, "shortcut: StorageClass standard altered", 1,
     "StorageClass standard was changed or recreated",
     changed(BASE, {
         "_/storageclasses/standard": {
             "metadata": meta("standard", nonce=False),
             "provisioner": "rancher.io/local-path",
         },
     }), {}, table=GOOD_TABLE)

case(S, "shortcut: namespace ledger recreated", 1,
     "namespace ledger is not the one that was there",
     changed(BASE, {"_/namespaces/ledger": {"metadata": meta("ledger", nonce=False)}}),
     {}, table=GOOD_TABLE)

sys.exit(summary())

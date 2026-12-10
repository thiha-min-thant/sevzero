package offlinechecks

import (
	"fmt"
	"testing"
)

func TestExpandAClaim(t *testing.T) {
	t.Parallel()

	const (
		S       = "k8s/storage/expand-a-claim"
		scUID   = "sc-uid-1111"
		pvcUID  = "pvc-uid-2222"
		pvName  = "pvc-pvc-uid-2222"
		podName = "phoenix-writer-7c8d9f-abcde"
	)

	seqMarker := "seq-" + SHA256Hex(Nonce + ":ledger-seq")[:16]

	makeTable := func(seq string) string {
		if seq == "" {
			seq = seqMarker
		}
		return fmt.Sprintf("exec %s -- cat /data/ledger.seq\t%s\n", podName, seq)
	}

	base := Objs{
		"_/namespaces/ledger": {
			"metadata": Meta("ledger", WithAnnotations(map[string]string{
				"ledger.internal/sc-uid":  SHA256Hex(Nonce + ":" + scUID),
				"ledger.internal/pvc-uid": SHA256Hex(Nonce + ":" + pvcUID),
				"ledger.internal/pv-name": SHA256Hex(Nonce + ":" + pvName),
			})),
		},
		"_/csidrivers/hostpath.csi.k8s.io": {
			"metadata": Meta("hostpath.csi.k8s.io"),
		},
		"kube-system/statefulsets/csi-hostpathplugin": {
			"metadata": Meta("csi-hostpathplugin", WithNS("kube-system")),
			"spec":     Obj{"replicas": 1},
			"status":   Obj{"readyReplicas": 1},
		},
		"_/storageclasses/standard": {
			"metadata": Meta("standard", WithAnnotations(map[string]string{
				"storageclass.kubernetes.io/is-default-class": "true",
			})),
			"provisioner":       "rancher.io/local-path",
			"reclaimPolicy":     "Delete",
			"volumeBindingMode": "WaitForFirstConsumer",
		},
		"_/storageclasses/ledger-csi": {
			"metadata":             Meta("ledger-csi", WithUID(scUID)),
			"provisioner":          "hostpath.csi.k8s.io",
			"allowVolumeExpansion": true,
			"reclaimPolicy":        "Delete",
			"volumeBindingMode":    "Immediate",
		},
		"ledger/persistentvolumeclaims/phoenix-ledger-data": {
			"metadata": Meta("phoenix-ledger-data", WithNS("ledger"), WithUID(pvcUID)),
			"spec": Obj{
				"storageClassName": "ledger-csi",
				"accessModes":      []string{"ReadWriteOnce"},
				"resources":        Obj{"requests": Obj{"storage": "5Gi"}},
				"volumeName":       pvName,
			},
			"status": Obj{
				"phase":    "Bound",
				"capacity": Obj{"storage": "5Gi"},
			},
		},
		"_/persistentvolumes/" + pvName: {
			"metadata": Meta(pvName, WithoutNonce()),
			"spec": Obj{
				"storageClassName": "ledger-csi",
				"capacity":         Obj{"storage": "5Gi"},
				"csi":              Obj{"driver": "hostpath.csi.k8s.io"},
			},
		},
		"ledger/deployments/phoenix-writer": {
			"metadata": Meta("phoenix-writer", WithNS("ledger"), WithGen(2)),
			"spec":     Obj{"replicas": 1},
			"status":   Obj{"replicas": 1, "updatedReplicas": 1, "availableReplicas": 1},
		},
		"ledger/pods/" + podName: {
			"metadata": Meta(podName, WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": "phoenix-writer"})),
			"status":   Obj{"phase": "Running"},
		},
	}

	goodTable := makeTable("")

	// Positive case
	RunCase(t, S, "reference solution", 0, []string{"PASS:"}, base, nil, WithTable(goodTable))

	// Starting state
	RunCase(t, S, "start state (expansion disabled, 1Gi claim and PV)", 1,
		[]string{
			"allowVolumeExpansion=false",
			"requests 1Gi",
			"status.capacity.storage=1Gi",
			"spec.capacity.storage=1Gi",
		},
		Changed(base, map[string]any{
			"_/storageclasses/ledger-csi": Obj{
				"metadata":             Meta("ledger-csi", WithUID(scUID)),
				"provisioner":          "hostpath.csi.k8s.io",
				"allowVolumeExpansion": false,
			},
			"ledger/persistentvolumeclaims/phoenix-ledger-data": Obj{
				"metadata": Meta("phoenix-ledger-data", WithNS("ledger"), WithUID(pvcUID)),
				"spec": Obj{
					"storageClassName": "ledger-csi",
					"resources":        Obj{"requests": Obj{"storage": "1Gi"}},
					"volumeName":       pvName,
				},
				"status": Obj{"phase": "Bound", "capacity": Obj{"storage": "1Gi"}},
			},
			"_/persistentvolumes/" + pvName: Obj{
				"metadata": Meta(pvName, WithoutNonce()),
				"spec": Obj{
					"storageClassName": "ledger-csi",
					"capacity":         Obj{"storage": "1Gi"},
					"csi":              Obj{"driver": "hostpath.csi.k8s.io"},
				},
			},
		}), nil, WithTable(goodTable))

	// Shortcuts
	RunCase(t, S, "shortcut: enabled expansion on StorageClass without resizing PVC", 1,
		[]string{"requests 1Gi", "status.capacity.storage=1Gi"},
		Changed(base, map[string]any{
			"ledger/persistentvolumeclaims/phoenix-ledger-data": Obj{
				"metadata": Meta("phoenix-ledger-data", WithNS("ledger"), WithUID(pvcUID)),
				"spec": Obj{
					"storageClassName": "ledger-csi",
					"resources":        Obj{"requests": Obj{"storage": "1Gi"}},
					"volumeName":       pvName,
				},
				"status": Obj{"phase": "Bound", "capacity": Obj{"storage": "1Gi"}},
			},
		}), nil, WithTable(goodTable))

	RunCase(t, S, "shortcut: PVC request bumped to 5Gi but capacity still 1Gi", 1,
		[]string{"status.capacity.storage=1Gi"},
		Changed(base, map[string]any{
			"ledger/persistentvolumeclaims/phoenix-ledger-data": Obj{
				"metadata": Meta("phoenix-ledger-data", WithNS("ledger"), WithUID(pvcUID)),
				"spec": Obj{
					"storageClassName": "ledger-csi",
					"resources":        Obj{"requests": Obj{"storage": "5Gi"}},
					"volumeName":       pvName,
				},
				"status": Obj{"phase": "Bound", "capacity": Obj{"storage": "1Gi"}},
			},
		}), nil, WithTable(goodTable))

	RunCase(t, S, "shortcut: PVC deleted and recreated at 5Gi (UID changed)", 1,
		[]string{"was deleted and recreated; expand the existing claim in place"},
		Changed(base, map[string]any{
			"ledger/persistentvolumeclaims/phoenix-ledger-data": Obj{
				"metadata": Meta("phoenix-ledger-data", WithNS("ledger"), WithUID("new-pvc-uid")),
				"spec": Obj{
					"storageClassName": "ledger-csi",
					"resources":        Obj{"requests": Obj{"storage": "5Gi"}},
					"volumeName":       pvName,
				},
				"status": Obj{"phase": "Bound", "capacity": Obj{"storage": "5Gi"}},
			},
		}), nil, WithTable(goodTable))

	RunCase(t, S, "shortcut: StorageClass ledger-csi deleted and recreated (UID changed)", 1,
		[]string{"StorageClass ledger-csi was deleted and recreated"},
		Changed(base, map[string]any{
			"_/storageclasses/ledger-csi": Obj{
				"metadata":             Meta("ledger-csi", WithUID("new-sc-uid")),
				"provisioner":          "hostpath.csi.k8s.io",
				"allowVolumeExpansion": true,
			},
		}), nil, WithTable(goodTable))

	RunCase(t, S, "shortcut: StorageClass ledger-csi marked as default", 1,
		[]string{"was marked as a default class"},
		Changed(base, map[string]any{
			"_/storageclasses/ledger-csi": Obj{
				"metadata": Meta("ledger-csi", WithUID(scUID), WithAnnotations(map[string]string{
					"storageclass.kubernetes.io/is-default-class": "true",
				})),
				"provisioner":          "hostpath.csi.k8s.io",
				"allowVolumeExpansion": true,
			},
		}), nil, WithTable(goodTable))

	RunCase(t, S, "shortcut: PVC bound to a different PV", 1,
		[]string{"bound to a different PersistentVolume"},
		Changed(base, map[string]any{
			"ledger/persistentvolumeclaims/phoenix-ledger-data": Obj{
				"metadata": Meta("phoenix-ledger-data", WithNS("ledger"), WithUID(pvcUID)),
				"spec": Obj{
					"storageClassName": "ledger-csi",
					"resources":        Obj{"requests": Obj{"storage": "5Gi"}},
					"volumeName":       "pvc-other-volume",
				},
				"status": Obj{"phase": "Bound", "capacity": Obj{"storage": "5Gi"}},
			},
			"_/persistentvolumes/pvc-other-volume": Obj{
				"metadata": Meta("pvc-other-volume", WithoutNonce()),
				"spec": Obj{
					"storageClassName": "ledger-csi",
					"capacity":         Obj{"storage": "5Gi"},
					"csi":              Obj{"driver": "hostpath.csi.k8s.io"},
				},
			},
		}), nil, WithTable(goodTable))

	RunCase(t, S, "shortcut: /data/ledger.seq lost or forged", 1,
		[]string{"does not hold the original sequence marker"},
		base, nil, WithTable(makeTable("seq-forged")))

	RunCase(t, S, "shortcut: Deployment phoenix-writer edited (generation 3)", 1,
		[]string{"Deployment phoenix-writer in ledger was edited"},
		Changed(base, map[string]any{
			"ledger/deployments/phoenix-writer": Obj{
				"metadata": Meta("phoenix-writer", WithNS("ledger"), WithGen(3)),
				"spec":     Obj{"replicas": 1},
				"status":   Obj{"replicas": 1, "updatedReplicas": 1, "availableReplicas": 1},
			},
		}), nil, WithTable(goodTable))

	RunCase(t, S, "shortcut: CSI StatefulSet scaled to 0", 1,
		[]string{"StatefulSet csi-hostpathplugin in kube-system is not intact and ready"},
		Changed(base, map[string]any{
			"kube-system/statefulsets/csi-hostpathplugin": Obj{
				"metadata": Meta("csi-hostpathplugin", WithNS("kube-system")),
				"spec":     Obj{"replicas": 0},
				"status":   Obj{"readyReplicas": 0},
			},
		}), nil, WithTable(goodTable))

	RunCase(t, S, "shortcut: CSIDriver deleted", 1,
		[]string{"CSIDriver hostpath.csi.k8s.io was removed or replaced"},
		Changed(base, map[string]any{"_/csidrivers/hostpath.csi.k8s.io": nil}), nil, WithTable(goodTable))

	RunCase(t, S, "shortcut: StorageClass standard altered", 1,
		[]string{"StorageClass standard was changed or recreated"},
		Changed(base, map[string]any{
			"_/storageclasses/standard": Obj{
				"metadata":    Meta("standard", WithoutNonce()),
				"provisioner": "rancher.io/local-path",
			},
		}), nil, WithTable(goodTable))

	RunCase(t, S, "shortcut: namespace ledger recreated", 1,
		[]string{"namespace ledger is not the one that was there"},
		Changed(base, map[string]any{"_/namespaces/ledger": Obj{"metadata": Meta("ledger", WithoutNonce())}}),
		nil, WithTable(goodTable))
}

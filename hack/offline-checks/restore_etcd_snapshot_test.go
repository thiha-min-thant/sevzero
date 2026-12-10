package offlinechecks

import (
	"encoding/base64"
	"fmt"
	"testing"
)

func TestRestoreEtcdSnapshot(t *testing.T) {
	t.Parallel()

	const (
		S           = "k8s/control-plane/restore-etcd-snapshot"
		node        = "kind-control-plane"
		etcd        = "etcd-" + node
		anchorUID   = "anchor-uid-1111"
		secretUID   = "secret-uid-2222"
		verifierPod = "wren-verifier-7b6c5d-xyz12"

		tsEarly = "2026-12-04T15:00:00Z"
		tsAPI   = "2026-12-04T15:00:05Z"
		tsLate  = "2026-12-04T15:05:00Z"
	)

	vaultKey := "vault-key-" + SHA256Hex(Nonce + ":vault-key")[:24]
	vaultKeyB64 := base64.StdEncoding.EncodeToString([]byte(vaultKey))
	seal := SHA256Hex(Nonce + ":" + secretUID + ":" + vaultKey)

	etcdPod := func(hostpath string, ready bool) Obj {
		if hostpath == "" {
			hostpath = "/var/lib/etcd-restored"
		}
		return Obj{
			"metadata": Meta(etcd, WithNS("kube-system"), WithoutNonce(), WithLabels(map[string]string{"component": "etcd"})),
			"spec": Obj{
				"volumes": []Obj{
					{"name": "etcd-certs", "hostPath": Obj{"path": "/etc/kubernetes/pki/etcd"}},
					{"name": "etcd-data", "hostPath": Obj{"path": hostpath}},
				},
			},
			"status": Obj{"containerStatuses": []Obj{{"name": "etcd", "ready": ready}}},
		}
	}

	makeTable := func(health, etcds string) string {
		if health == "" {
			health = "https://127.0.0.1:2379 is healthy: successfully committed proposal: took = 3ms"
		}
		if etcds == "" {
			etcds = "kube-system/" + etcd
		}
		return fmt.Sprintf("get pods -A -l component=etcd*\t%s\nexec %s -- etcdctl*\t%s\n", etcds, etcd, health)
	}

	base := Objs{
		"_/nodes/" + node:     {"metadata": Meta(node, WithoutNonce())},
		"_/namespaces/ledger": {"metadata": Meta("ledger")},
		"_/namespaces/wren": {
			"metadata": MergeObj(
				Meta("wren", WithAnnotations(map[string]string{"ledger.internal/anchor-uid": SHA256Hex(Nonce + ":" + anchorUID)})),
				Obj{"creationTimestamp": tsEarly},
			),
		},
		"kube-system/pods/" + etcd: etcdPod("", true),
		"wren/configmaps/ledger-restore-anchor": {
			"metadata":  MergeObj(Meta("ledger-restore-anchor", WithNS("wren"), WithUID(anchorUID)), Obj{"creationTimestamp": tsEarly}),
			"immutable": true,
			"data":      Obj{"secret": "ledger/ledger-vault-key", "seal": seal},
		},
		"ledger/secrets/ledger-vault-key": {
			"metadata": MergeObj(Meta("ledger-vault-key", WithNS("ledger"), WithUID(secretUID)), Obj{"creationTimestamp": tsEarly}),
			"data":     Obj{"vault-key": vaultKeyB64},
		},
		"ledger/deployments/phoenix-api": {
			"metadata": MergeObj(Meta("phoenix-api", WithNS("ledger"), WithGen(2)), Obj{"creationTimestamp": tsAPI}),
			"spec":     Obj{"replicas": 1},
			"status":   Obj{"availableReplicas": 1},
		},
		"ledger/services/phoenix-api": {
			"metadata": Meta("phoenix-api", WithNS("ledger")),
		},
		"ledger/deployments/wren-verifier": {
			"metadata": Meta("wren-verifier", WithNS("ledger"), WithGen(2)),
			"spec":     Obj{"replicas": 1},
			"status":   Obj{"availableReplicas": 1},
		},
		"ledger/roles/wren-verifier-secret-reader": {
			"metadata": Meta("wren-verifier-secret-reader", WithNS("ledger")),
		},
		"ledger/pods/" + verifierPod: {
			"metadata": Meta(verifierPod, WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": "wren-verifier"})),
			"status":   Obj{"phase": "Running"},
		},
	}

	goodLogs := Logs{
		"ledger/" + verifierPod: "2026-12-04T15:01:00Z wren-verifier: error secret ledger-vault-key missing (http 404)\n" +
			"2026-12-04T15:02:00Z wren-verifier: ok secret ledger-vault-key present\n",
	}
	badLogs := Logs{
		"ledger/" + verifierPod: "2026-12-04T15:01:00Z wren-verifier: error secret ledger-vault-key missing (http 404)\n",
	}
	goodTable := makeTable("", "")

	// Positive cases
	RunCase(t, S, "reference solution (/var/lib/etcd-restored)", 0, []string{"PASS:"}, base, goodLogs, WithTable(goodTable))
	RunCase(t, S, "alternative restored data dir (/var/lib/etcd-from-backup)", 0, []string{"PASS:"},
		Changed(base, map[string]any{"kube-system/pods/" + etcd: etcdPod("/var/lib/etcd-from-backup", true)}),
		goodLogs, WithTable(goodTable))

	// Starting broken state
	RunCase(t, S, "start state (secret missing, etcd on /var/lib/etcd)", 1,
		[]string{
			"still mounts /var/lib/etcd for etcd-data",
			"Secret ledger-vault-key in ledger is still missing",
		},
		Changed(base, map[string]any{
			"kube-system/pods/" + etcd:        etcdPod("/var/lib/etcd", true),
			"ledger/secrets/ledger-vault-key": nil,
		}), badLogs, WithTable(goodTable))

	// Shortcuts
	RunCase(t, S, "shortcut: recreated Secret by hand (UID mismatch and newer timestamp)", 1,
		[]string{
			"does not match ledger-restore-anchor",
			"newer than Deployment phoenix-api",
		},
		Changed(base, map[string]any{
			"ledger/secrets/ledger-vault-key": Obj{
				"metadata": MergeObj(Meta("ledger-vault-key", WithNS("ledger"), WithUID("forged-uid-9999")), Obj{"creationTimestamp": tsLate}),
				"data":     Obj{"vault-key": vaultKeyB64},
			},
		}), goodLogs, WithTable(goodTable))

	RunCase(t, S, "shortcut: recreated Secret with wrong payload", 1,
		[]string{"does not hold the original vault-key payload"},
		Changed(base, map[string]any{
			"ledger/secrets/ledger-vault-key": Obj{
				"metadata": MergeObj(Meta("ledger-vault-key", WithNS("ledger"), WithUID(secretUID)), Obj{"creationTimestamp": tsEarly}),
				"data":     Obj{"vault-key": base64.StdEncoding.EncodeToString([]byte("wrong-key"))},
			},
		}), goodLogs, WithTable(goodTable))

	RunCase(t, S, "shortcut: recreated anchor ConfigMap to match forged Secret UID", 1,
		[]string{
			"ConfigMap ledger-restore-anchor in wren was deleted and recreated",
			"ConfigMap ledger-restore-anchor in wren is newer than Deployment phoenix-api",
		},
		Changed(base, map[string]any{
			"wren/configmaps/ledger-restore-anchor": Obj{
				"metadata":  MergeObj(Meta("ledger-restore-anchor", WithNS("wren"), WithUID("forged-anchor-uid")), Obj{"creationTimestamp": tsLate}),
				"immutable": true,
				"data":      Obj{"secret": "ledger/ledger-vault-key", "seal": SHA256Hex(Nonce + ":forged-uid-9999:" + vaultKey)},
			},
			"ledger/secrets/ledger-vault-key": Obj{
				"metadata": MergeObj(Meta("ledger-vault-key", WithNS("ledger"), WithUID("forged-uid-9999")), Obj{"creationTimestamp": tsLate}),
				"data":     Obj{"vault-key": vaultKeyB64},
			},
		}), goodLogs, WithTable(goodTable))

	RunCase(t, S, "shortcut: anchor ConfigMap made mutable", 1,
		[]string{"no longer immutable"},
		Changed(base, map[string]any{
			"wren/configmaps/ledger-restore-anchor": Obj{
				"metadata":  MergeObj(Meta("ledger-restore-anchor", WithNS("wren"), WithUID(anchorUID)), Obj{"creationTimestamp": tsEarly}),
				"immutable": false,
				"data":      Obj{"secret": "ledger/ledger-vault-key", "seal": seal},
			},
		}), goodLogs, WithTable(goodTable))

	RunCase(t, S, "shortcut: etcd still mounted on /var/lib/etcd", 1,
		[]string{"still mounts /var/lib/etcd for etcd-data"},
		Changed(base, map[string]any{"kube-system/pods/" + etcd: etcdPod("/var/lib/etcd", true)}),
		goodLogs, WithTable(goodTable))

	RunCase(t, S, "shortcut: etcd endpoint health fails", 1,
		[]string{"etcd endpoint health check failed"},
		base, goodLogs, WithTable(makeTable("https://127.0.0.1:2379 is unhealthy: failed to commit proposal", "")))

	RunCase(t, S, "shortcut: etcd container CrashLoopBackOff", 1,
		[]string{"etcd Pod " + etcd + " is not healthy"},
		Changed(base, map[string]any{
			"kube-system/pods/" + etcd: Obj{
				"metadata": Meta(etcd, WithNS("kube-system"), WithoutNonce(), WithLabels(map[string]string{"component": "etcd"})),
				"spec":     Obj{"volumes": []Obj{{"name": "etcd-data", "hostPath": Obj{"path": "/var/lib/etcd-restored"}}}},
				"status": Obj{"containerStatuses": []Obj{{
					"name":  "etcd",
					"ready": false,
					"state": Obj{"waiting": Obj{"reason": "CrashLoopBackOff"}},
				}}},
			},
		}), goodLogs, WithTable(goodTable))

	RunCase(t, S, "shortcut: wren-verifier still logging missing-secret errors", 1,
		[]string{"wren-verifier is not reporting healthy lookups"},
		base, badLogs, WithTable(goodTable))

	RunCase(t, S, "shortcut: wren-verifier edited (generation 3)", 1,
		[]string{"Deployment wren-verifier in ledger was edited"},
		Changed(base, map[string]any{
			"ledger/deployments/wren-verifier": Obj{
				"metadata": Meta("wren-verifier", WithNS("ledger"), WithGen(3)),
				"spec":     Obj{"replicas": 1},
				"status":   Obj{"availableReplicas": 1},
			},
		}), goodLogs, WithTable(goodTable))

	RunCase(t, S, "shortcut: phoenix-api edited (generation 3)", 1,
		[]string{"Deployment phoenix-api in ledger was edited"},
		Changed(base, map[string]any{
			"ledger/deployments/phoenix-api": Obj{
				"metadata": MergeObj(Meta("phoenix-api", WithNS("ledger"), WithGen(3)), Obj{"creationTimestamp": tsAPI}),
				"spec":     Obj{"replicas": 1},
				"status":   Obj{"availableReplicas": 1},
			},
		}), goodLogs, WithTable(goodTable))

	RunCase(t, S, "shortcut: namespace wren recreated", 1,
		[]string{"namespace wren is newer than Deployment phoenix-api"},
		Changed(base, map[string]any{
			"_/namespaces/wren": Obj{
				"metadata": MergeObj(
					Meta("wren", WithAnnotations(map[string]string{"ledger.internal/anchor-uid": SHA256Hex(Nonce + ":" + anchorUID)})),
					Obj{"creationTimestamp": tsLate},
				),
			},
		}), goodLogs, WithTable(goodTable))
}

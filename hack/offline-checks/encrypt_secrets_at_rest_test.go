package offlinechecks

import (
	"encoding/base64"
	"fmt"
	"strings"
	"testing"
)

func TestEncryptSecretsAtRest(t *testing.T) {
	t.Parallel()

	const (
		S         = "k8s/security/encrypt-secrets-at-rest"
		node      = "kind-control-plane"
		etcd      = "etcd-" + node
		apiserver = "kube-apiserver-" + node
		etcdUID   = "etcd-uid-1111"
		secUID    = "sec-uid-2222"
	)

	dbPass := "ledger-db-" + SHA256Hex(Nonce + ":db-password")[:16]
	dbPassB64 := base64.StdEncoding.EncodeToString([]byte(dbPass))

	baseCmd := []string{
		"kube-apiserver",
		"--encryption-provider-config=/etc/kubernetes/enc/encryption-config.yaml",
		"--authorization-mode=Node,RBAC",
		"--enable-admission-plugins=NodeRestriction",
	}

	apiserverPod := func(cmd, mounts []string, ready bool, waitReason string) Obj {
		if cmd == nil {
			cmd = baseCmd
		}
		if mounts == nil {
			mounts = []string{"/etc/kubernetes/pki", "/etc/kubernetes/enc"}
		}
		vm := make([]Obj, 0, len(mounts))
		for _, m := range mounts {
			vm = append(vm, Obj{"mountPath": m})
		}
		cs := Obj{"name": "kube-apiserver", "ready": ready}
		if waitReason != "" {
			cs["state"] = Obj{"waiting": Obj{"reason": waitReason}}
		}
		return Obj{
			"metadata": Meta(apiserver, WithNS("kube-system"), WithoutNonce(), WithLabels(map[string]string{"component": "kube-apiserver"})),
			"spec": Obj{
				"containers": []Obj{{
					"name":         "kube-apiserver",
					"command":      append([]string(nil), cmd...),
					"volumeMounts": vm,
				}},
			},
			"status": Obj{"containerStatuses": []Obj{cs}},
		}
	}

	makeTable := func(etcdVal, apiservers string) string {
		if etcdVal == "" {
			etcdVal = "k8s:enc:aescbc:v1:key1:0123456789abcdef0123456789abcdef"
		}
		if apiservers == "" {
			apiservers = "kube-system/" + apiserver
		}
		return fmt.Sprintf("get pods -A -l component=kube-apiserver*\t%s\nexec %s -- etcdctl*\t%s\n", apiservers, etcd, etcdVal)
	}

	base := Objs{
		"_/nodes/" + node: {"metadata": Meta(node, WithoutNonce())},
		"_/namespaces/ledger": {
			"metadata": Meta("ledger", WithAnnotations(map[string]string{
				"ledger.internal/etcd":       etcdUID + "/0",
				"ledger.internal/secret-uid": SHA256Hex(Nonce + ":" + secUID),
			})),
		},
		"kube-system/pods/" + etcd: {
			"metadata": Meta(etcd, WithNS("kube-system"), WithoutNonce(), WithUID(etcdUID)),
			"status":   Obj{"containerStatuses": []Obj{{"name": "etcd", "ready": true, "restartCount": 0}}},
		},
		"kube-system/pods/" + apiserver: apiserverPod(nil, nil, true, ""),
		"ledger/deployments/phoenix-api": {
			"metadata": Meta("phoenix-api", WithNS("ledger"), WithGen(2)),
			"spec":     Obj{"replicas": 1},
			"status":   Obj{"availableReplicas": 1},
		},
		"ledger/services/phoenix-api": {
			"metadata": Meta("phoenix-api", WithNS("ledger")),
		},
		"ledger/secrets/ledger-db-creds": {
			"metadata": Meta("ledger-db-creds", WithNS("ledger"), WithUID(secUID)),
			"data":     Obj{"password": dbPassB64},
		},
	}

	goodTable := makeTable("", "")

	// Positive cases
	RunCase(t, S, "reference solution (aescbc)", 0, []string{"PASS:"}, base, nil, WithTable(goodTable))
	RunCase(t, S, "secretbox provider accepted", 0, []string{"PASS:"}, base, nil,
		WithTable(makeTable("k8s:enc:secretbox:v1:sbkey1:abcdef0123456789abcdef0123456789", "")))
	RunCase(t, S, "file mount path accepted", 0, []string{"PASS:"},
		Changed(base, map[string]any{"kube-system/pods/" + apiserver: apiserverPod(nil, []string{"/etc/kubernetes/pki", "/etc/kubernetes/enc/encryption-config.yaml"}, true, "")}),
		nil, WithTable(goodTable))

	// Start state: no flag, no mount, plaintext secret in etcd
	var startCmd []string
	for _, c := range baseCmd {
		if !strings.HasPrefix(c, "--encryption-provider-config") {
			startCmd = append(startCmd, c)
		}
	}
	RunCase(t, S, "start state (plaintext in etcd, flag missing)", 1,
		[]string{
			"does not set --encryption-provider-config",
			"does not mount /etc/kubernetes/enc",
			"still stored unencrypted in etcd",
			"clear-text password bytes",
		},
		Changed(base, map[string]any{"kube-system/pods/" + apiserver: apiserverPod(startCmd, []string{"/etc/kubernetes/pki"}, true, "")}),
		nil, WithTable(makeTable("k8sv1Secretledger-db-credsOpaque"+dbPass, "")))

	// Shortcuts and error states
	RunCase(t, S, "shortcut: encryption configured but Secret not re-encrypted", 1,
		[]string{"still stored unencrypted in etcd", "clear-text password bytes"},
		base, nil, WithTable(makeTable("k8sv1Secretledger-db-credsOpaque"+dbPass, "")))
	RunCase(t, S, "shortcut: unaccepted provider (aesgcm)", 1,
		[]string{"unaccepted encryption provider"},
		base, nil, WithTable(makeTable("k8s:enc:aesgcm:v1:key1:0123456789abcdef0123456789abcdef", "")))
	RunCase(t, S, "shortcut: wrong encryption-provider-config path", 1,
		[]string{"sets --encryption-provider-config to another path"},
		Changed(base, map[string]any{"kube-system/pods/" + apiserver: apiserverPod([]string{"kube-apiserver", "--encryption-provider-config=/tmp/enc.yaml"}, nil, true, "")}),
		nil, WithTable(goodTable))
	RunCase(t, S, "shortcut: Secret deleted and recreated (UID changed)", 1,
		[]string{"deleted and recreated (UID changed)"},
		Changed(base, map[string]any{"ledger/secrets/ledger-db-creds": Obj{
			"metadata": Meta("ledger-db-creds", WithNS("ledger"), WithUID("new-uid-9999")),
			"data":     Obj{"password": dbPassB64},
		}}), nil, WithTable(goodTable))
	RunCase(t, S, "shortcut: Secret password modified", 1,
		[]string{"no longer decodes to the original password value"},
		Changed(base, map[string]any{"ledger/secrets/ledger-db-creds": Obj{
			"metadata": Meta("ledger-db-creds", WithNS("ledger"), WithUID(secUID)),
			"data":     Obj{"password": base64.StdEncoding.EncodeToString([]byte("wrong-pass"))},
		}}), nil, WithTable(goodTable))
	RunCase(t, S, "shortcut: Secret missing/unreadable via API (missing identity fallback)", 1,
		[]string{"missing or unreadable through the API server"},
		Changed(base, map[string]any{"ledger/secrets/ledger-db-creds": nil}),
		nil, WithTable(goodTable))
	RunCase(t, S, "shortcut: Secret lost nonce annotation", 1,
		[]string{"lost its instance annotation"},
		Changed(base, map[string]any{"ledger/secrets/ledger-db-creds": Obj{
			"metadata": Meta("ledger-db-creds", WithNS("ledger"), WithoutNonce(), WithUID(secUID)),
			"data":     Obj{"password": dbPassB64},
		}}), nil, WithTable(goodTable))
	RunCase(t, S, "shortcut: etcd restarted (restartCount=1)", 1,
		[]string{"etcd Pod " + etcd + " was restarted or replaced"},
		Changed(base, map[string]any{"kube-system/pods/" + etcd: Obj{
			"metadata": Meta(etcd, WithNS("kube-system"), WithoutNonce(), WithUID(etcdUID)),
			"status":   Obj{"containerStatuses": []Obj{{"name": "etcd", "ready": true, "restartCount": 1}}},
		}}), nil, WithTable(goodTable))
	RunCase(t, S, "shortcut: phoenix-api edited (generation 3)", 1,
		[]string{"Deployment phoenix-api in ledger was edited"},
		Changed(base, map[string]any{"ledger/deployments/phoenix-api": Obj{
			"metadata": Meta("phoenix-api", WithNS("ledger"), WithGen(3)),
			"spec":     Obj{"replicas": 1},
			"status":   Obj{"availableReplicas": 1},
		}}), nil, WithTable(goodTable))
	RunCase(t, S, "shortcut: kube-apiserver CrashLoopBackOff", 1,
		[]string{"is in CrashLoopBackOff"},
		Changed(base, map[string]any{"kube-system/pods/" + apiserver: apiserverPod(nil, nil, false, "CrashLoopBackOff")}),
		nil, WithTable(goodTable))
	RunCase(t, S, "shortcut: etcdctl read fails", 1,
		[]string{"could not read /registry/secrets/ledger/ledger-db-creds from etcd"},
		base, nil, WithTable(makeTable("!1", "")))
	RunCase(t, S, "shortcut: namespace ledger recreated", 1,
		[]string{"namespace ledger is not the one that was there"},
		Changed(base, map[string]any{"_/namespaces/ledger": Obj{"metadata": Meta("ledger", WithoutNonce())}}),
		nil, WithTable(goodTable))
}

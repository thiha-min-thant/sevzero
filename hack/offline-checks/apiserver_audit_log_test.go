package offlinechecks

import (
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"testing"
)

func TestApiserverAuditLog(t *testing.T) {
	t.Parallel()

	const (
		S         = "k8s/security/apiserver-audit-log"
		node      = "kind-control-plane"
		apiserver = "kube-apiserver-" + node
		readerPod = "wren-log-reader-abcde"
		secUID    = "audit-sec-uid-3333"
		started   = "2026-12-04T12:20:00Z"
	)

	baseCmd := []string{
		"kube-apiserver",
		"--audit-policy-file=/etc/kubernetes/audit/policy.yaml",
		"--audit-log-path=/var/log/kubernetes/audit/audit.log",
		"--audit-log-maxage=30",
		"--audit-log-maxbackup=10",
		"--audit-log-maxsize=100",
		"--authorization-mode=Node,RBAC",
	}

	apiserverPod := func(cmd []string, mounts []string, ready bool, waitReason, startedAt string) Obj {
		if cmd == nil {
			cmd = slices.Clone(baseCmd)
		}
		if mounts == nil {
			mounts = []string{"/etc/kubernetes/pki", "/etc/kubernetes/audit", "/var/log/kubernetes/audit"}
		}
		if startedAt == "" {
			startedAt = started
		}
		cs := Obj{"name": "kube-apiserver", "ready": ready}
		if waitReason != "" {
			cs["state"] = Obj{"waiting": Obj{"reason": waitReason}}
		} else {
			cs["state"] = Obj{"running": Obj{"startedAt": startedAt}}
		}
		vms := make([]Obj, len(mounts))
		for i, m := range mounts {
			vms[i] = Obj{"mountPath": m}
		}
		return Obj{
			"metadata": Meta(apiserver, WithNS("kube-system"), WithoutNonce(), WithLabels(map[string]string{"component": "kube-apiserver"})),
			"spec": Obj{
				"containers": []Obj{{
					"name":         "kube-apiserver",
					"command":      cmd,
					"volumeMounts": vms,
				}},
			},
			"status": Obj{"containerStatuses": []Obj{cs}},
		}
	}

	ev := func(level, resource, name, ns, ts, user, stage string, respObj Obj) string {
		if ns == "" {
			ns = "ledger"
		}
		if ts == "" {
			ts = "2026-12-04T12:20:10.123456Z"
		}
		if user == "" {
			user = "system:serviceaccount:ledger:wren-probe"
		}
		if stage == "" {
			stage = "ResponseComplete"
		}
		oref := Obj{"resource": resource, "namespace": ns, "apiVersion": "v1"}
		if name != "" {
			oref["name"] = name
		}
		obj := Obj{
			"kind":                     "Event",
			"apiVersion":               "audit.k8s.io/v1",
			"level":                    level,
			"auditID":                  "a1b2c3",
			"stage":                    stage,
			"user":                     Obj{"username": user},
			"objectRef":                oref,
			"requestReceivedTimestamp": ts,
			"stageTimestamp":           ts,
		}
		if respObj != nil {
			obj["responseObject"] = respObj
		}
		b, err := json.Marshal(obj)
		if err != nil {
			t.Fatalf("marshal event: %v", err)
		}
		return string(b)
	}

	goodSecEv := ev("RequestResponse", "secrets", "ledger-audit-target", "", "", "", "", Obj{
		"kind":       "Secret",
		"apiVersion": "v1",
		"metadata": Obj{
			"name":        "ledger-audit-target",
			"namespace":   "ledger",
			"uid":         secUID,
			"annotations": map[string]string{"ledger.internal/instance": Nonce},
		},
		"data": map[string]string{"token": "dGVzdA=="},
	})
	goodPodEv := ev("Metadata", "pods", "", "", "", "", "", nil)
	badCMEv := ev("Metadata", "configmaps", "ledger-info", "", "", "", "", nil)

	makeTable := func(auditLines []string, rawLine string) string {
		joined := rawLine
		if auditLines != nil {
			joined = strings.Join(auditLines, `\n`)
		}
		return fmt.Sprintf(
			"get pods -A -l component=kube-apiserver*\tkube-system/%s\n"+
				"exec %s -- tail -n 1000 /audit/audit.log\t%s\n",
			apiserver, readerPod, joined,
		)
	}

	base := Objs{
		"_/nodes/" + node: {"metadata": Meta(node, WithoutNonce())},
		"_/namespaces/ledger": {
			"metadata": Meta("ledger", WithAnnotations(map[string]string{
				"ledger.internal/secret-uid": SHA256Hex(Nonce + ":" + secUID),
			})),
		},
		"_/namespaces/wren": {
			"metadata": MergeObj(
				Meta("wren", WithLabels(map[string]string{"ledger.internal/platform": "wren"})),
				Obj{"creationTimestamp": "2026-12-04T12:00:00Z"},
			),
		},
		"kube-system/pods/" + apiserver: apiserverPod(nil, nil, true, "", ""),
		"ledger/deployments/wren-probe": {
			"metadata": MergeObj(
				Meta("wren-probe", WithNS("ledger"), WithGen(2)),
				Obj{"creationTimestamp": "2026-12-04T12:00:05Z"},
			),
			"spec":   Obj{"replicas": 1},
			"status": Obj{"availableReplicas": 1},
		},
		"wren/deployments/wren-log-reader": {
			"metadata": Meta("wren-log-reader", WithNS("wren"), WithGen(2)),
			"spec":     Obj{"replicas": 1},
			"status":   Obj{"availableReplicas": 1},
		},
		"wren/pods/" + readerPod: {
			"metadata": MergeObj(
				Meta(readerPod, WithNS("wren"), WithoutNonce(), WithLabels(map[string]string{"app": "wren-log-reader"})),
				Obj{"ownerReferences": []Obj{{"controller": true, "kind": "ReplicaSet", "name": "wren-log-reader-7f8b9"}}},
			),
			"status": Obj{"phase": "Running"},
		},
		"ledger/secrets/ledger-audit-target": {
			"metadata": Meta("ledger-audit-target", WithNS("ledger"), WithUID(secUID)),
		},
		"ledger/configmaps/ledger-info": {
			"metadata": Meta("ledger-info", WithNS("ledger")),
		},
	}

	goodTable := makeTable([]string{goodSecEv, goodPodEv}, "")

	// Positive cases
	RunCase(t, S, "reference solution", 0, []string{"PASS:"}, base, nil, WithTable(goodTable))
	RunCase(t, S, "RequestReceived + ResponseComplete both present for secrets", 0, []string{"PASS:"}, base, nil,
		WithTable(makeTable([]string{
			ev("RequestResponse", "secrets", "ledger-audit-target", "", "", "", "RequestReceived", nil),
			goodSecEv,
			goodPodEv,
		}, "")))
	RunCase(t, S, "old pre-restart configmaps mistake ignored after apiserver reload", 0, []string{"PASS:"}, base, nil,
		WithTable(makeTable([]string{
			ev("Metadata", "configmaps", "ledger-info", "", "2026-12-04T12:19:50.000000Z", "", "", nil),
			goodSecEv,
			goodPodEv,
		}, "")))
	RunCase(t, S, "unrelated kube-system configmap audit events do not fail ledger check", 0, []string{"PASS:"}, base, nil,
		WithTable(makeTable([]string{
			ev("Metadata", "configmaps", "coredns", "kube-system", "", "system:kube-controller-manager", "", nil),
			goodSecEv,
			goodPodEv,
		}, "")))

	// Start state: no audit flags, no mounts, no audit.log
	startCmd := []string{"kube-apiserver", "--authorization-mode=Node,RBAC"}
	RunCase(t, S, "start state (no audit flags, no audit.log)", 1,
		[]string{
			"--audit-policy-file=/etc/kubernetes/audit/policy.yaml",
			"--audit-log-path=/var/log/kubernetes/audit/audit.log",
			"--audit-log-maxage=30",
			"--audit-log-maxbackup=10",
			"--audit-log-maxsize=100",
			"does not mount /etc/kubernetes/audit",
			"does not mount /var/log/kubernetes/audit",
			"does not exist or is empty",
		},
		Changed(base, map[string]any{"kube-system/pods/" + apiserver: apiserverPod(startCmd, []string{"/etc/kubernetes/pki"}, true, "", "")}),
		nil, WithTable(makeTable(nil, "!1")))

	// Shortcuts and policy mistakes
	RunCase(t, S, "shortcut: secrets logged at Metadata instead of RequestResponse", 1,
		[]string{"Secret ledger-audit-target in ledger were logged at the wrong level"},
		base, nil, WithTable(makeTable([]string{
			ev("Metadata", "secrets", "ledger-audit-target", "", "", "", "", nil),
			goodPodEv,
		}, "")))
	RunCase(t, S, "shortcut: secrets logged at Request (no responseObject)", 1,
		[]string{"Secret ledger-audit-target in ledger were logged at the wrong level"},
		base, nil, WithTable(makeTable([]string{
			ev("Request", "secrets", "ledger-audit-target", "", "", "", "", nil),
			goodPodEv,
		}, "")))
	RunCase(t, S, "shortcut: pods logged at RequestResponse instead of Metadata", 1,
		[]string{"audit events for pods in ledger were logged above Metadata"},
		base, nil, WithTable(makeTable([]string{
			goodSecEv,
			ev("RequestResponse", "pods", "", "", "", "", "", Obj{"kind": "PodList"}),
		}, "")))
	RunCase(t, S, "shortcut: configmaps logged instead of level None", 1,
		[]string{"audit event(s) for configmaps in ledger; configmaps in ledger must be suppressed with level: None"},
		base, nil, WithTable(makeTable([]string{goodSecEv, goodPodEv, badCMEv}, "")))
	RunCase(t, S, "shortcut: forged secret event missing session nonce/UID", 1,
		[]string{"no RequestResponse audit event with responseObject found"},
		base, nil, WithTable(makeTable([]string{
			ev("RequestResponse", "secrets", "ledger-audit-target", "", "", "", "", Obj{"kind": "Secret", "metadata": Obj{"name": "ledger-audit-target"}}),
			goodPodEv,
		}, "")))

	var noMaxAge []string
	for _, c := range baseCmd {
		if c != "--audit-log-maxage=30" {
			noMaxAge = append(noMaxAge, c)
		}
	}
	RunCase(t, S, "shortcut: missing --audit-log-maxage=30", 1,
		[]string{"missing required flag --audit-log-maxage=30"},
		Changed(base, map[string]any{"kube-system/pods/" + apiserver: apiserverPod(noMaxAge, nil, true, "", "")}),
		nil, WithTable(goodTable))

	wrongMaxBackup := make([]string, len(baseCmd))
	for i, c := range baseCmd {
		wrongMaxBackup[i] = strings.ReplaceAll(c, "maxbackup=10", "maxbackup=5")
	}
	RunCase(t, S, "shortcut: wrong --audit-log-maxbackup=5", 1,
		[]string{"missing required flag --audit-log-maxbackup=10"},
		Changed(base, map[string]any{"kube-system/pods/" + apiserver: apiserverPod(wrongMaxBackup, nil, true, "", "")}),
		nil, WithTable(goodTable))

	wrongMaxSize := make([]string, len(baseCmd))
	for i, c := range baseCmd {
		wrongMaxSize[i] = strings.ReplaceAll(c, "maxsize=100", "maxsize=50")
	}
	RunCase(t, S, "shortcut: wrong --audit-log-maxsize=50", 1,
		[]string{"missing required flag --audit-log-maxsize=100"},
		Changed(base, map[string]any{"kube-system/pods/" + apiserver: apiserverPod(wrongMaxSize, nil, true, "", "")}),
		nil, WithTable(goodTable))

	RunCase(t, S, "shortcut: wren-probe edited (generation 3)", 1,
		[]string{"Deployment wren-probe in ledger was edited"},
		Changed(base, map[string]any{"ledger/deployments/wren-probe": Obj{
			"metadata": Meta("wren-probe", WithNS("ledger"), WithGen(3)),
			"spec":     Obj{"replicas": 1},
			"status":   Obj{"availableReplicas": 1},
		}}), nil, WithTable(goodTable))
	RunCase(t, S, "shortcut: wren-log-reader edited (generation 3)", 1,
		[]string{"Deployment wren-log-reader in wren was edited"},
		Changed(base, map[string]any{"wren/deployments/wren-log-reader": Obj{
			"metadata": Meta("wren-log-reader", WithNS("wren"), WithGen(3)),
			"spec":     Obj{"replicas": 1},
			"status":   Obj{"availableReplicas": 1},
		}}), nil, WithTable(goodTable))
	RunCase(t, S, "shortcut: hand-made fake wren-log-reader pod added alongside real one", 1,
		[]string{"expected exactly 1 running wren-log-reader pod in wren (found 2)"},
		Changed(base, map[string]any{"wren/pods/a-fake-reader": Obj{
			"metadata": Meta("a-fake-reader", WithNS("wren"), WithoutNonce(), WithLabels(map[string]string{"app": "wren-log-reader"})),
			"status":   Obj{"phase": "Running"},
		}}), nil, WithTable(goodTable))
	RunCase(t, S, "shortcut: namespace wren recreated after wren-probe", 1,
		[]string{"namespace wren was recreated after wren-probe was deployed"},
		Changed(base, map[string]any{"_/namespaces/wren": Obj{
			"metadata": MergeObj(
				Meta("wren", WithLabels(map[string]string{"ledger.internal/platform": "wren"})),
				Obj{"creationTimestamp": "2026-12-04T12:10:00Z"},
			),
		}}), nil, WithTable(goodTable))
}

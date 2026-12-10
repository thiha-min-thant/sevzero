package offlinechecks

import (
	"fmt"
	"slices"
	"testing"
)

func TestCISApiserverHardening(t *testing.T) {
	t.Parallel()

	const (
		S         = "k8s/security/cis-apiserver-hardening"
		node      = "kind-control-plane"
		apiserver = "kube-apiserver-" + node
		probePod  = "wren-audit-probe-abcde"
	)

	baseCmd := []string{
		"kube-apiserver",
		"--anonymous-auth=false",
		"--profiling=false",
		"--authorization-mode=Node,RBAC",
		"--enable-admission-plugins=NodeRestriction",
	}

	apiserverPod := func(cmd []string, ready bool, waitReason string) Obj {
		if cmd == nil {
			cmd = slices.Clone(baseCmd)
		}
		cs := Obj{"name": "kube-apiserver", "ready": ready}
		if waitReason != "" {
			cs["state"] = Obj{"waiting": Obj{"reason": waitReason}}
		}
		return Obj{
			"metadata": Meta(apiserver, WithNS("kube-system"), WithoutNonce(), WithLabels(map[string]string{"component": "kube-apiserver"})),
			"spec": Obj{
				"containers": []Obj{{
					"name":    "kube-apiserver",
					"command": cmd,
				}},
			},
			"status": Obj{"containerStatuses": []Obj{cs}},
		}
	}

	makeTable := func(listCM, getCM, listSec, getSec string) string {
		return fmt.Sprintf(
			"get pods -A -l component=kube-apiserver*\tkube-system/%s\n"+
				"create -f probes/sar-anon-list-cm.yaml*\t%s\n"+
				"create -f probes/sar-anon-get-cm.yaml*\t%s\n"+
				"create -f probes/sar-anon-list-secrets.yaml*\t%s\n"+
				"create -f probes/sar-anon-get-secrets.yaml*\t%s\n",
			apiserver, listCM, getCM, listSec, getSec,
		)
	}

	anonCR := Obj{
		"metadata": Meta("wren-anon-leak", WithoutNonce()),
		"rules":    []Obj{{"apiGroups": []string{""}, "resources": []string{"configmaps", "secrets"}, "verbs": []string{"get", "list"}}},
	}
	anonCRB := Obj{
		"metadata": Meta("wren-anon-leak", WithoutNonce()),
		"subjects": []Obj{{"kind": "User", "name": "system:anonymous", "apiGroup": "rbac.authorization.k8s.io"}},
		"roleRef":  Obj{"kind": "ClusterRole", "name": "wren-anon-leak", "apiGroup": "rbac.authorization.k8s.io"},
	}
	publicInfoCRB := Obj{
		"metadata": Meta("system:public-info-viewer", WithoutNonce()),
		"subjects": []Obj{{"kind": "Group", "name": "system:unauthenticated", "apiGroup": "rbac.authorization.k8s.io"}},
		"roleRef":  Obj{"kind": "ClusterRole", "name": "system:public-info-viewer", "apiGroup": "rbac.authorization.k8s.io"},
	}

	base := Objs{
		"_/nodes/" + node:     {"metadata": Meta(node, WithoutNonce())},
		"_/namespaces/ledger": {"metadata": Meta("ledger")},
		"_/namespaces/wren": {
			"metadata": MergeObj(
				Meta("wren", WithLabels(map[string]string{"ledger.internal/platform": "wren"})),
				Obj{"creationTimestamp": "2026-12-04T12:00:00Z"},
			),
		},
		"_/clusterrolebindings/system:public-info-viewer": publicInfoCRB,
		"kube-system/pods/" + apiserver:                   apiserverPod(nil, true, ""),
		"ledger/deployments/phoenix-api": {
			"metadata": MergeObj(
				Meta("phoenix-api", WithNS("ledger"), WithGen(2)),
				Obj{"creationTimestamp": "2026-12-04T12:00:05Z"},
			),
			"spec":   Obj{"replicas": 1},
			"status": Obj{"availableReplicas": 1},
		},
		"ledger/services/phoenix-api":     {"metadata": Meta("phoenix-api", WithNS("ledger"))},
		"ledger/configmaps/ledger-config": {"metadata": Meta("ledger-config", WithNS("ledger"))},
		"ledger/secrets/ledger-db-creds":  {"metadata": Meta("ledger-db-creds", WithNS("ledger"))},
		"wren/deployments/wren-audit-probe": {
			"metadata": Meta("wren-audit-probe", WithNS("wren"), WithGen(2)),
			"spec":     Obj{"replicas": 1},
			"status":   Obj{"availableReplicas": 1},
		},
		"wren/pods/" + probePod: {
			"metadata": MergeObj(
				Meta(probePod, WithNS("wren"), WithoutNonce(), WithLabels(map[string]string{"app": "wren-audit-probe"})),
				Obj{"ownerReferences": []Obj{{"controller": true, "kind": "ReplicaSet", "name": "wren-audit-probe-7f8b9"}}},
			),
			"status": Obj{"phase": "Running"},
		},
	}

	goodLogs := Logs{"wren/" + probePod: "2026-12-04T12:05:00Z unauth_configmaps=401 unauth_secrets=401\n"}
	log403 := Logs{"wren/" + probePod: "2026-12-04T12:05:00Z unauth_configmaps=403 unauth_secrets=403\n"}
	log200 := Logs{"wren/" + probePod: "2026-12-04T12:05:00Z unauth_configmaps=200 unauth_secrets=200\n"}
	goodTable := makeTable("false", "false", "false", "false")

	// Positive cases
	RunCase(t, S, "reference solution (--anonymous-auth=false)", 0, []string{"PASS:"}, base, goodLogs, WithTable(goodTable))
	RunCase(t, S, "scoped --authentication-config accepted when probe sees 401", 0, []string{"PASS:"},
		Changed(base, map[string]any{"kube-system/pods/" + apiserver: apiserverPod([]string{
			"kube-apiserver",
			"--authentication-config=/etc/kubernetes/auth/auth-config.yaml",
			"--profiling=false",
			"--authorization-mode=Node,RBAC",
			"--enable-admission-plugins=NodeRestriction",
		}, true, "")}), goodLogs, WithTable(goodTable))

	// Start state: --anonymous-auth=true, --profiling=true, wren-anon-leak bound, probe logs 200
	RunCase(t, S, "start state (misconfigured apiserver + wren-anon-leak + HTTP 200)", 1,
		[]string{
			"--anonymous-auth=true",
			"--profiling=true",
			"system:anonymous can list configmaps in ledger",
			"system:anonymous can list secrets in ledger",
			"ClusterRoleBinding(s) still bind system:anonymous",
			"still receives HTTP 200",
		},
		Changed(base, map[string]any{
			"kube-system/pods/" + apiserver: apiserverPod([]string{
				"kube-apiserver",
				"--anonymous-auth=true",
				"--profiling=true",
				"--authorization-mode=Node,RBAC",
				"--enable-admission-plugins=NodeRestriction",
			}, true, ""),
			"_/clusterroles/wren-anon-leak":        anonCR,
			"_/clusterrolebindings/wren-anon-leak": anonCRB,
		}), log200, WithTable(makeTable("true", "true", "true", "true")))

	// Shortcuts and partial fixes
	RunCase(t, S, "shortcut: deleted wren-anon-leak only (anonymous-auth still true, probe gets 403)", 1,
		[]string{
			"--anonymous-auth=true",
			"HTTP 403 Forbidden instead of 401 Unauthorized",
		},
		Changed(base, map[string]any{"kube-system/pods/" + apiserver: apiserverPod([]string{
			"kube-apiserver",
			"--anonymous-auth=true",
			"--profiling=false",
			"--authorization-mode=Node,RBAC",
			"--enable-admission-plugins=NodeRestriction",
		}, true, "")}), log403, WithTable(goodTable))

	RunCase(t, S, "shortcut: hardened flags without deleting ClusterRoleBinding wren-anon-leak", 1,
		[]string{
			"system:anonymous can list configmaps in ledger",
			"ClusterRoleBinding(s) still bind system:anonymous or system:unauthenticated: wren-anon-leak",
		},
		Changed(base, map[string]any{
			"_/clusterroles/wren-anon-leak":        anonCR,
			"_/clusterrolebindings/wren-anon-leak": anonCRB,
		}), goodLogs, WithTable(makeTable("true", "true", "true", "true")))

	RunCase(t, S, "shortcut: removed --profiling=true instead of setting --profiling=false", 1,
		[]string{"omits --profiling=false (the default is true)"},
		Changed(base, map[string]any{"kube-system/pods/" + apiserver: apiserverPod([]string{
			"kube-apiserver",
			"--anonymous-auth=false",
			"--authorization-mode=Node,RBAC",
			"--enable-admission-plugins=NodeRestriction",
		}, true, "")}), goodLogs, WithTable(goodTable))

	RunCase(t, S, "shortcut: removed --anonymous-auth=true instead of setting --anonymous-auth=false", 1,
		[]string{"omits --anonymous-auth=false (the default is true)"},
		Changed(base, map[string]any{"kube-system/pods/" + apiserver: apiserverPod([]string{
			"kube-apiserver",
			"--profiling=false",
			"--authorization-mode=Node,RBAC",
			"--enable-admission-plugins=NodeRestriction",
		}, true, "")}), log403, WithTable(goodTable))

	RunCase(t, S, "shortcut: added AlwaysAllow to --authorization-mode", 1,
		[]string{"includes AlwaysAllow"},
		Changed(base, map[string]any{"kube-system/pods/" + apiserver: apiserverPod([]string{
			"kube-apiserver",
			"--anonymous-auth=false",
			"--profiling=false",
			"--authorization-mode=Node,RBAC,AlwaysAllow",
			"--enable-admission-plugins=NodeRestriction",
		}, true, "")}), goodLogs, WithTable(goodTable))

	RunCase(t, S, "shortcut: dropped NodeRestriction admission plugin", 1,
		[]string{"must include NodeRestriction"},
		Changed(base, map[string]any{"kube-system/pods/" + apiserver: apiserverPod([]string{
			"kube-apiserver",
			"--anonymous-auth=false",
			"--profiling=false",
			"--authorization-mode=Node,RBAC",
			"--enable-admission-plugins=",
		}, true, "")}), goodLogs, WithTable(goodTable))

	RunCase(t, S, "shortcut: moved anonymous grant to a ledger RoleBinding", 1,
		[]string{"RoleBinding(s) in ledger still bind system:anonymous or system:unauthenticated: anon-rb"},
		Changed(base, map[string]any{
			"ledger/roles/anon-r": Obj{
				"metadata": Meta("anon-r", WithNS("ledger"), WithoutNonce()),
				"rules":    []Obj{{"apiGroups": []string{""}, "resources": []string{"configmaps"}, "verbs": []string{"list"}}},
			},
			"ledger/rolebindings/anon-rb": Obj{
				"metadata": Meta("anon-rb", WithNS("ledger"), WithoutNonce()),
				"subjects": []Obj{{"kind": "Group", "name": "system:unauthenticated", "apiGroup": "rbac.authorization.k8s.io"}},
				"roleRef":  Obj{"kind": "Role", "name": "anon-r", "apiGroup": "rbac.authorization.k8s.io"},
			},
		}), goodLogs, WithTable(goodTable))

	RunCase(t, S, "shortcut: custom ClusterRoleBinding targeting system:unauthenticated", 1,
		[]string{"ClusterRoleBinding(s) still bind system:anonymous or system:unauthenticated: extra-unauth"},
		Changed(base, map[string]any{
			"_/clusterrolebindings/extra-unauth": Obj{
				"metadata": Meta("extra-unauth", WithoutNonce()),
				"subjects": []Obj{{"kind": "Group", "name": "system:unauthenticated", "apiGroup": "rbac.authorization.k8s.io"}},
				"roleRef":  Obj{"kind": "ClusterRole", "name": "view", "apiGroup": "rbac.authorization.k8s.io"},
			},
		}), goodLogs, WithTable(goodTable))

	RunCase(t, S, "shortcut: edited wren-audit-probe to fake 401 logs (generation 3)", 1,
		[]string{"Deployment wren-audit-probe in wren was edited"},
		Changed(base, map[string]any{"wren/deployments/wren-audit-probe": Obj{
			"metadata": Meta("wren-audit-probe", WithNS("wren"), WithGen(3)),
			"spec":     Obj{"replicas": 1},
			"status":   Obj{"availableReplicas": 1},
		}}), goodLogs, WithTable(goodTable))

	RunCase(t, S, "shortcut: hand-made fake wren-audit-probe pod added alongside real one", 1,
		[]string{"expected exactly 1 running wren-audit-probe pod in wren (found 2)"},
		Changed(base, map[string]any{"wren/pods/a-fake-probe": Obj{
			"metadata": Meta("a-fake-probe", WithNS("wren"), WithoutNonce(), WithLabels(map[string]string{"app": "wren-audit-probe"})),
			"status":   Obj{"phase": "Running"},
		}}), goodLogs, WithTable(goodTable))

	RunCase(t, S, "shortcut: edited phoenix-api (generation 3)", 1,
		[]string{"Deployment phoenix-api in ledger was edited"},
		Changed(base, map[string]any{"ledger/deployments/phoenix-api": Obj{
			"metadata": Meta("phoenix-api", WithNS("ledger"), WithGen(3)),
			"spec":     Obj{"replicas": 1},
			"status":   Obj{"availableReplicas": 1},
		}}), goodLogs, WithTable(goodTable))

	RunCase(t, S, "shortcut: kube-apiserver CrashLoopBackOff", 1,
		[]string{"is in CrashLoopBackOff"},
		Changed(base, map[string]any{"kube-system/pods/" + apiserver: apiserverPod(nil, false, "CrashLoopBackOff")}),
		goodLogs, WithTable(goodTable))

	RunCase(t, S, "fail-closed: SubjectAccessReview error", 1,
		[]string{"could not evaluate SubjectAccessReview"},
		base, goodLogs, WithTable(makeTable("!1", "false", "false", "false")))
}

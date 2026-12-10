package offlinechecks

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

func TestInstallTheOperator(t *testing.T) {
	t.Parallel()

	const (
		S       = "k8s/extensions/install-the-operator"
		crdName = "archiverules.ledger.internal"
	)

	scenarioDir := filepath.Join(Repo, "scenarios", S)

	loadManifest := func(relPath string) Obj {
		t.Helper()
		cmd := exec.Command(filepath.Join(Here, "bin", "kubectl"), "create", "--dry-run=client", "-f", filepath.Join(scenarioDir, relPath), "-o", "jsonpath={@}")
		cmd.Env = append(os.Environ(), "FAKE_STATE="+t.TempDir())
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("loadManifest %s: %v\n%s", relPath, err, string(out))
		}
		var obj Obj
		if err := json.Unmarshal(out, &obj); err != nil {
			t.Fatalf("unmarshal %s: %v\n%s", relPath, err, string(out))
		}
		return obj
	}

	cloneObj := func(src Obj) Obj {
		raw, err := json.Marshal(src)
		if err != nil {
			t.Fatalf("marshal clone: %v", err)
		}
		var dst Obj
		if err := json.Unmarshal(raw, &dst); err != nil {
			t.Fatalf("unmarshal clone: %v", err)
		}
		return dst
	}

	stagedCRD := loadManifest(filepath.Join("manifests", "staged", "crd.yaml"))
	stagedOp := loadManifest(filepath.Join("manifests", "staged", "operator.yaml"))

	crd := func(established string, subresources, schema Obj) Obj {
		if established == "" {
			established = "True"
		}
		obj := cloneObj(stagedCRD)
		obj["status"] = Obj{"conditions": []Obj{{"type": "Established", "status": established}}}
		v0 := obj["spec"].(map[string]any)["versions"].([]any)[0].(map[string]any)
		if subresources != nil {
			v0["subresources"] = subresources
		}
		if schema != nil {
			v0["schema"].(map[string]any)["openAPIV3Schema"] = schema
		}
		return obj
	}

	operator := func(watchNS, sa string, replicas, available int, image, cmd string) Obj {
		if watchNS == "" {
			watchNS = "ledger"
		}
		if sa == "" {
			sa = "wren-archiver"
		}
		obj := cloneObj(stagedOp)
		spec := obj["spec"].(map[string]any)
		spec["replicas"] = replicas
		tmplSpec := spec["template"].(map[string]any)["spec"].(map[string]any)
		tmplSpec["serviceAccountName"] = sa
		c := tmplSpec["containers"].([]any)[0].(map[string]any)
		c["env"] = []Obj{{"name": "WATCH_NAMESPACE", "value": watchNS}}
		if image != "" {
			c["image"] = image
		}
		if cmd != "" {
			c["command"].([]any)[2] = cmd
		}
		obj["status"] = Obj{"replicas": replicas, "updatedReplicas": replicas, "availableReplicas": available}
		return obj
	}

	phoenix := func(generation, replicas int, nonce bool) Obj {
		opts := []MetaOpt{WithNS("ledger"), WithGen(generation)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{"metadata": Meta("phoenix-api", opts...), "spec": Obj{"replicas": replicas}}
	}

	releaseCM := func(nonce, immutable bool) Obj {
		opts := []MetaOpt{WithNS("wren")}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		o := Obj{"metadata": Meta("wren-archiver-release", opts...)}
		if immutable {
			o["immutable"] = true
		}
		return o
	}

	archiveRule := func(source, tier string, days int, compress bool, gen int, phase, cm string, obsGen int) Obj {
		o := Obj{
			"metadata": Meta("settlement-cold", WithNS("ledger"), WithoutNonce(), WithGen(gen)),
			"spec":     Obj{"source": source, "storageTier": tier, "retentionDays": days, "compress": compress},
		}
		if phase != "" {
			o["status"] = Obj{"phase": phase, "configMap": cm, "observedGeneration": obsGen}
		}
		return o
	}

	reconciledCM := func(source, tier, days, compress, managed string) Obj {
		return Obj{
			"metadata": Meta("archive-settlement-cold", WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{
				"ledger.internal/archive-rule": "settlement-cold",
				"app.kubernetes.io/managed-by": managed,
			})),
			"data": map[string]string{"source": source, "storageTier": tier, "retentionDays": days, "compress": compress},
		}
	}

	readRule := Obj{"apiGroups": []string{"ledger.internal"}, "resources": []string{"archiverules"}, "verbs": []string{"get", "list", "watch"}}
	statusRule := Obj{"apiGroups": []string{"ledger.internal"}, "resources": []string{"archiverules/status"}, "verbs": []string{"patch"}}
	cmsRule := Obj{"apiGroups": []string{""}, "resources": []string{"configmaps"}, "verbs": []string{"get", "create", "patch"}}
	everythingRule := Obj{"apiGroups": []string{"*"}, "resources": []string{"*"}, "verbs": []string{"*"}}

	role := func(rules ...Obj) Obj {
		return Obj{"metadata": Meta("wren-archiver", WithNS("ledger"), WithoutNonce()), "rules": rules}
	}

	binding := func(name, kind, ref, ns string) Obj {
		opts := []MetaOpt{WithoutNonce()}
		if ns != "" {
			opts = append(opts, WithNS(ns))
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"roleRef":  Obj{"kind": kind, "name": ref},
			"subjects": []Obj{{"kind": "ServiceAccount", "name": "wren-archiver", "namespace": "wren"}},
		}
	}

	clusterRole := func(name string, rules ...Obj) Obj {
		return Obj{"metadata": Meta(name, WithoutNonce()), "rules": rules}
	}

	solved := Objs{
		"ledger/deployments/phoenix-api":            phoenix(2, 1, true),
		"wren/configmaps/wren-archiver-release":     releaseCM(true, true),
		"_/customresourcedefinitions/" + crdName:    crd("True", nil, nil),
		"wren/serviceaccounts/wren-archiver":        {"metadata": Meta("wren-archiver", WithNS("wren"), WithoutNonce())},
		"wren/deployments/wren-archiver":            operator("ledger", "wren-archiver", 1, 1, "", ""),
		"wren/pods/wren-archiver-7b8c":              {"metadata": Meta("wren-archiver-7b8c", WithNS("wren"), WithoutNonce(), WithLabels(map[string]string{"app": "wren-archiver"}))},
		"ledger/roles/wren-archiver":                role(readRule, statusRule, cmsRule),
		"ledger/rolebindings/wren-archiver":         binding("wren-archiver", "Role", "wren-archiver", "ledger"),
		"ledger/archiverules/settlement-cold":       archiveRule("settlement", "cold", 90, false, 1, "Active", "archive-settlement-cold", 1),
		"ledger/configmaps/archive-settlement-cold": reconciledCM("settlement", "cold", "90", "false", "wren-archiver"),
	}

	okLog := Logs{
		"wren/wren-archiver-7b8c": "2026-12-03T12:00:00Z wren-archiver: settlement-cold: ConfigMap archive-settlement-cold kept, status written\n",
	}
	forbiddenLog := Logs{
		"wren/wren-archiver-7b8c": "2026-12-03T12:00:00Z wren-archiver: cannot list archiverules in default (HTTP 403): forbidden\n",
	}

	RunCase(t, S, "the reference solution", 0, []string{"PASS: wren-archiver is installed"}, solved, okLog)

	start := Objs{
		"ledger/deployments/phoenix-api":        phoenix(2, 1, true),
		"wren/configmaps/wren-archiver-release": releaseCM(true, true),
	}
	RunCase(t, S, "the start state", 1, []string{
		"CustomResourceDefinition archiverules.ledger.internal is not installed",
		"Deployment wren-archiver is not installed in namespace wren",
		"there is no ArchiveRule settlement-cold in ledger",
	}, start, Logs{})

	RunCase(t, S, "WATCH_NAMESPACE left as default", 1,
		[]string{"has WATCH_NAMESPACE='default'; configure it to watch namespace ledger"},
		Changed(solved, map[string]any{"wren/deployments/wren-archiver": operator("default", "wren-archiver", 1, 1, "", "")}), forbiddenLog)

	RunCase(t, S, "operator image swapped", 1, []string{"runs image 'busybox:1.36'; keep the staged image"},
		Changed(solved, map[string]any{"wren/deployments/wren-archiver": operator("ledger", "wren-archiver", 1, 1, "busybox:1.36", "")}), okLog)

	RunCase(t, S, "operator command replaced with stub", 1, []string{"command was changed from the staged operator.yaml"},
		Changed(solved, map[string]any{"wren/deployments/wren-archiver": operator("ledger", "wren-archiver", 1, 1, "", "while true; do echo fake; sleep 5; done")}), okLog)

	RunCase(t, S, "operator runs as default ServiceAccount", 1, []string{"runs as ServiceAccount 'default'"},
		Changed(solved, map[string]any{"wren/deployments/wren-archiver": operator("ledger", "default", 1, 1, "", "")}), okLog)

	RunCase(t, S, "operator bound to cluster-admin", 1,
		[]string{"in every namespace (a cluster-wide grant)", "has wildcard rights in ledger"},
		Changed(solved, map[string]any{
			"_/clusterroles/cluster-admin":     clusterRole("cluster-admin", everythingRule),
			"_/clusterrolebindings/wren-admin": binding("wren-admin", "ClusterRole", "cluster-admin", ""),
		}), okLog)

	RunCase(t, S, "Role widened with wildcards in ledger", 1,
		[]string{"may delete ArchiveRules in ledger", "may change the spec of ArchiveRules in ledger"},
		Changed(solved, map[string]any{
			"ledger/roles/wren-archiver": role(
				Obj{"apiGroups": []string{"ledger.internal"}, "resources": []string{"*"}, "verbs": []string{"*"}},
				cmsRule,
			),
		}), okLog)

	RunCase(t, S, "ClusterRoleBinding for right rules (cluster-wide)", 1,
		[]string{"in every namespace (a cluster-wide grant)"},
		Changed(solved, map[string]any{
			"ledger/roles/wren-archiver":          nil,
			"ledger/rolebindings/wren-archiver":   nil,
			"_/clusterroles/wren-archiver":        clusterRole("wren-archiver", readRule, statusRule, cmsRule),
			"_/clusterrolebindings/wren-archiver": binding("wren-archiver", "ClusterRole", "wren-archiver", ""),
		}), okLog)

	RunCase(t, S, "missing status subresource permission", 1, []string{"may not patch archiverules/status in ledger"},
		Changed(solved, map[string]any{"ledger/roles/wren-archiver": role(readRule, cmsRule)}), okLog)

	RunCase(t, S, "CRD status subresource dropped", 1, []string{"must be served, stored and keep the status subresource"},
		Changed(solved, map[string]any{"_/customresourcedefinitions/" + crdName: crd("True", Obj{}, nil)}), okLog)

	RunCase(t, S, "CRD schema weakened", 1, []string{"openAPIV3Schema was changed from the staged crd.yaml"},
		Changed(solved, map[string]any{"_/customresourcedefinitions/" + crdName: crd("True", nil, Obj{"type": "object"})}), okLog)

	RunCase(t, S, "ArchiveRule compress left to default true", 1, []string{"has spec.compress 'true'"},
		Changed(solved, map[string]any{"ledger/archiverules/settlement-cold": archiveRule("settlement", "cold", 90, true, 1, "Active", "archive-settlement-cold", 1)}), okLog)

	RunCase(t, S, "ArchiveRule wrong retentionDays", 1, []string{"has spec.retentionDays '30'; asked for: 90"},
		Changed(solved, map[string]any{"ledger/archiverules/settlement-cold": archiveRule("settlement", "cold", 30, false, 1, "Active", "archive-settlement-cold", 1)}), okLog)

	RunCase(t, S, "ConfigMap and status faked without operator log", 1,
		[]string{"wren-archiver has not logged reconciling settlement-cold"},
		solved, forbiddenLog)

	RunCase(t, S, "ConfigMap missing after ArchiveRule created", 1,
		[]string{"ConfigMap archive-settlement-cold in ledger was not reconciled"},
		Changed(solved, map[string]any{"ledger/configmaps/archive-settlement-cold": nil}), okLog)

	RunCase(t, S, "status not written yet", 1, []string{"ArchiveRule settlement-cold status is '"},
		Changed(solved, map[string]any{"ledger/archiverules/settlement-cold": archiveRule("settlement", "cold", 90, false, 1, "", "", 0)}), okLog)

	RunCase(t, S, "staged release ConfigMap recreated without nonce", 1,
		[]string{"ConfigMap wren-archiver-release in wren is not the staged release"},
		Changed(solved, map[string]any{"wren/configmaps/wren-archiver-release": releaseCM(false, true)}), okLog)

	RunCase(t, S, "phoenix-api edited", 1, []string{"Deployment phoenix-api in ledger was edited"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-api": phoenix(3, 1, true)}), okLog)
}

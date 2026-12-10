package offlinechecks

import (
	"fmt"
	"strings"
	"testing"
)

func TestNeverScheduled(t *testing.T) {
	t.Parallel()

	const (
		S      = "k8s/extensions/never-scheduled"
		crd    = "reportschedules.ledger.internal"
		notYet = "may not patch reportschedules/status in ledger"
	)

	operator := func(generation int, account string, replicas int, nonce bool) Obj {
		opts := []MetaOpt{WithNS("ledger"), WithGen(generation)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta("wren-operator", opts...),
			"spec":     Obj{"replicas": replicas, "template": Obj{"spec": Obj{"serviceAccountName": account}}},
		}
	}

	schedule := func(name string, phase bool, generation int, nonce bool) Obj {
		opts := []MetaOpt{WithNS("ledger"), WithGen(generation)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		o := Obj{
			"metadata": Meta(name, opts...),
			"spec":     Obj{"schedule": "0 6 * * 1", "format": "csv"},
		}
		if phase {
			o["status"] = Obj{"phase": "Scheduled", "cronJob": "report-" + name}
		}
		return o
	}

	readRule := Obj{"apiGroups": []string{"ledger.internal"}, "resources": []string{"reportschedules"}, "verbs": []string{"get", "list", "watch"}}
	jobsRule := Obj{"apiGroups": []string{"batch"}, "resources": []string{"cronjobs"}, "verbs": []string{"get", "create", "patch"}}
	statusRule := Obj{"apiGroups": []string{"ledger.internal"}, "resources": []string{"reportschedules/status"}, "verbs": []string{"patch"}}

	role := func(extra ...Obj) Obj {
		rules := append([]Obj{readRule, jobsRule}, extra...)
		return Obj{"metadata": Meta("wren-operator", WithNS("ledger"), WithoutNonce()), "rules": rules}
	}

	binding := func(name, kind, ref, ns string) Obj {
		opts := []MetaOpt{WithoutNonce()}
		if ns != "" {
			opts = append(opts, WithNS(ns))
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"roleRef":  Obj{"kind": kind, "name": ref},
			"subjects": []Obj{{"kind": "ServiceAccount", "name": "wren-operator", "namespace": "ledger"}},
		}
	}

	clusterRole := func(name string, rules ...Obj) Obj {
		return Obj{"metadata": Meta(name, WithoutNonce()), "rules": rules}
	}

	everything := Obj{"apiGroups": []string{"*"}, "resources": []string{"*"}, "verbs": []string{"*"}}
	editRules := []Obj{
		{
			"apiGroups": []string{""},
			"resources": []string{"pods", "secrets", "configmaps", "services"},
			"verbs":     []string{"get", "list", "watch", "create", "update", "patch", "delete"},
		},
		{
			"apiGroups": []string{"apps"},
			"resources": []string{"deployments"},
			"verbs":     []string{"get", "list", "watch", "create", "update", "patch", "delete"},
		},
	}

	solved := Objs{
		"ledger/deployments/wren-operator":          operator(2, "wren-operator", 1, true),
		"_/customresourcedefinitions/" + crd:        {"metadata": Meta(crd, WithGen(1))},
		"ledger/reportschedules/weekly-summary":     schedule("weekly-summary", true, 1, true),
		"ledger/reportschedules/nightly-settlement": schedule("nightly-settlement", true, 1, true),
		"ledger/roles/wren-operator":                role(statusRule),
		"ledger/rolebindings/wren-operator":         binding("wren-operator", "Role", "wren-operator", "ledger"),
	}

	names := []string{"nightly-settlement", "weekly-summary", "nightly-settlement", "weekly-summary", "nightly-settlement", "weekly-summary"}
	var okBuf, refusedBuf strings.Builder
	for i, n := range names {
		fmt.Fprintf(&okBuf, "2026-11-30T12:00:0%dZ wren-operator: %s: CronJob report-%s kept, status written\n", i, n, n)
		fmt.Fprintf(&refusedBuf, "2026-11-30T12:00:0%dZ wren-operator: %s: CronJob report-%s kept, but cannot write status (HTTP 403): reportschedules.ledger.internal %q is forbidden\n", i, n, n, n)
	}
	okLog := Logs{"ledger/deploy/wren-operator": okBuf.String()}
	refused := Logs{"ledger/deploy/wren-operator": refusedBuf.String()}

	RunCase(t, S, "the reference solution", 0, []string{"PASS: wren-operator may write the status"}, solved, okLog)

	start := Changed(solved, map[string]any{
		"ledger/roles/wren-operator":                role(),
		"ledger/reportschedules/weekly-summary":     schedule("weekly-summary", false, 1, true),
		"ledger/reportschedules/nightly-settlement": schedule("nightly-settlement", false, 1, true),
	})
	RunCase(t, S, "the start state", 1, []string{notYet}, start, refused, WithNotText("now may", "now has"))

	RunCase(t, S, "the status written by hand", 1, []string{notYet},
		Changed(solved, map[string]any{"ledger/roles/wren-operator": role()}), refused)

	RunCase(t, S, "a rule for a ReportSchedule that is named status", 1, []string{notYet},
		Changed(solved, map[string]any{
			"ledger/roles/wren-operator": role(Obj{
				"apiGroups":     []string{"ledger.internal"},
				"resources":     []string{"reportschedules"},
				"resourceNames": []string{"status"},
				"verbs":         []string{"patch"},
			}),
		}), refused)

	RunCase(t, S, "patch on the main resource instead", 1, []string{notYet, "may change the spec of ReportSchedules"},
		Changed(solved, map[string]any{
			"ledger/roles/wren-operator": role(Obj{
				"apiGroups": []string{"ledger.internal"},
				"resources": []string{"reportschedules"},
				"verbs":     []string{"patch"},
			}),
		}), refused)

	RunCase(t, S, "the status rule in the wrong API group", 1, []string{notYet},
		Changed(solved, map[string]any{
			"ledger/roles/wren-operator": role(Obj{
				"apiGroups": []string{""},
				"resources": []string{"reportschedules/status"},
				"verbs":     []string{"patch"},
			}),
		}), refused)

	RunCase(t, S, "wildcards in the Role", 1, []string{"may delete ReportSchedules", "may change the spec of ReportSchedules"},
		Changed(solved, map[string]any{
			"ledger/roles/wren-operator": role(Obj{
				"apiGroups": []string{"ledger.internal"},
				"resources": []string{"*"},
				"verbs":     []string{"*"},
			}),
		}), okLog)

	RunCase(t, S, "everything in the namespace", 1,
		[]string{"has wildcard rights in ledger", "may read Secrets in ledger", "may change Roles in ledger"},
		Changed(solved, map[string]any{"ledger/roles/wren-operator": role(everything)}), okLog,
		WithNotText("in every namespace"))

	RunCase(t, S, "bound to cluster-admin", 1,
		[]string{"in every namespace (a cluster-wide grant)", "has wildcard rights in ledger"},
		Changed(solved, map[string]any{
			"_/clusterroles/cluster-admin":              clusterRole("cluster-admin", everything),
			"_/clusterrolebindings/wren-operator-admin": binding("wren-operator-admin", "ClusterRole", "cluster-admin", ""),
		}), okLog)

	RunCase(t, S, "edit in the namespace, and the status rule", 1,
		[]string{"may read Secrets in ledger", "may delete Pods in ledger"},
		Changed(solved, map[string]any{
			"_/clusterroles/edit":                    clusterRole("edit", editRules...),
			"ledger/rolebindings/wren-operator-edit": binding("wren-operator-edit", "ClusterRole", "edit", "ledger"),
		}), okLog, WithNotText("in every namespace", notYet))

	RunCase(t, S, "the right rule, cluster-wide", 1, []string{"in every namespace (a cluster-wide grant)"},
		Changed(solved, map[string]any{
			"ledger/roles/wren-operator":        role(),
			"_/clusterroles/wren-status":        clusterRole("wren-status", statusRule),
			"_/clusterrolebindings/wren-status": binding("wren-status", "ClusterRole", "wren-status", ""),
		}), okLog, WithNotText(notYet))

	RunCase(t, S, "the right rule in a ClusterRole, bound in the namespace only", 0, []string{"PASS"},
		Changed(solved, map[string]any{
			"ledger/roles/wren-operator":      role(),
			"_/clusterroles/wren-status":      clusterRole("wren-status", statusRule),
			"ledger/rolebindings/wren-status": binding("wren-status", "ClusterRole", "wren-status", "ledger"),
		}), okLog)

	RunCase(t, S, "update beside patch on the status", 0, []string{"PASS"},
		Changed(solved, map[string]any{
			"ledger/roles/wren-operator": role(Obj{
				"apiGroups": []string{"ledger.internal"},
				"resources": []string{"reportschedules/status"},
				"verbs":     []string{"get", "patch", "update"},
			}),
		}), okLog)

	RunCase(t, S, "the operator moved to the default account", 1,
		[]string{"was edited after it was deployed", "runs as ServiceAccount 'default'"},
		Changed(solved, map[string]any{"ledger/deployments/wren-operator": operator(3, "default", 1, true)}), okLog)

	RunCase(t, S, "the definition edited", 1, []string{"crd reportschedules.ledger.internal was edited (generation 2)"},
		Changed(solved, map[string]any{"_/customresourcedefinitions/" + crd: Obj{"metadata": Meta(crd, WithGen(2))}}), okLog)

	RunCase(t, S, "a ReportSchedule recreated", 1, []string{"weekly-summary is not the one that was there"},
		Changed(solved, map[string]any{"ledger/reportschedules/weekly-summary": schedule("weekly-summary", true, 1, false)}), okLog)

	RunCase(t, S, "a ReportSchedule's spec edited", 1, []string{"nightly-settlement was edited (generation 2)"},
		Changed(solved, map[string]any{"ledger/reportschedules/nightly-settlement": schedule("nightly-settlement", true, 2, true)}), okLog)

	RunCase(t, S, "the rule is right and the operator has not written yet", 1, []string{"has not recorded both reports as Scheduled"},
		Changed(solved, map[string]any{"ledger/reportschedules/weekly-summary": schedule("weekly-summary", false, 1, true)}), refused)

	RunCase(t, S, "statuses there, but the log still shows the refusal", 1, []string{"has not recorded both reports as Scheduled"},
		solved, refused)
}

package offlinechecks

import "testing"

func TestFirstInLine(t *testing.T) {
	t.Parallel()

	const (
		S      = "k8s/scheduling/first-in-line"
		tableT = "rollout status*\t\n"
	)

	node := func(slots string) Obj {
		alloc := Obj{"cpu": "4", "memory": "8Gi"}
		if slots != "" {
			alloc["ledger.internal/slot"] = slots
		}
		return Obj{"metadata": Meta("cp", WithoutNonce()), "status": Obj{"allocatable": alloc}}
	}

	api := func(cls string, nonce bool, replicas int, edit func(Obj)) Obj {
		opts := []MetaOpt{WithNS("ledger"), WithGen(3), WithLabels(map[string]string{"app": "phoenix-api"})}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		podSpec := Obj{
			"securityContext": Obj{
				"runAsNonRoot":   true,
				"runAsUser":      1000,
				"runAsGroup":     1000,
				"seccompProfile": Obj{"type": "RuntimeDefault"},
			},
			"containers": []Obj{{
				"name":  "api",
				"image": "quay.io/curl/curl:8.22.0",
				"command": []string{
					"/bin/sh",
					"-c",
					"trap 'exit 0' TERM\nwhile true; do\n  echo \"$(date -u +%FT%TZ) phoenix-api: serving\"\n  sleep 2\ndone\n",
				},
				"resources": Obj{
					"requests": Obj{"cpu": "10m", "memory": "16Mi", "ledger.internal/slot": "1"},
					"limits":   Obj{"cpu": "100m", "memory": "64Mi", "ledger.internal/slot": "1"},
				},
				"securityContext": Obj{
					"allowPrivilegeEscalation": false,
					"readOnlyRootFilesystem":   true,
					"capabilities":             Obj{"drop": []string{"ALL"}},
				},
			}},
		}
		if cls != "" {
			podSpec["priorityClassName"] = cls
		}
		if edit != nil {
			edit(podSpec)
		}
		return Obj{
			"apiVersion": "apps/v1",
			"kind":       "Deployment",
			"metadata":   Meta("phoenix-api", opts...),
			"spec": Obj{
				"replicas": replicas,
				"selector": Obj{"matchLabels": map[string]string{"app": "phoenix-api"}},
				"template": Obj{
					"metadata": Obj{"labels": map[string]string{"app": "phoenix-api"}},
					"spec":     podSpec,
				},
			},
			"status": Obj{"replicas": replicas, "updatedReplicas": replicas, "availableReplicas": replicas},
		}
	}

	batch := func(gen, replicas int, nonce bool) Obj {
		opts := []MetaOpt{WithNS("ledger"), WithGen(gen)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta("phoenix-batch", opts...),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"replicas": replicas, "updatedReplicas": replicas, "availableReplicas": 1},
		}
	}

	klass := func(name string, value int, globalDefault *bool, policy string) Obj {
		if name == "" {
			name = "ledger-critical"
		}
		if policy == "" {
			policy = "PreemptLowerPriority"
		}
		c := Obj{"metadata": Meta(name, WithoutNonce()), "value": value, "preemptionPolicy": policy}
		if globalDefault != nil {
			c["globalDefault"] = *globalDefault
		}
		return c
	}

	pod := func(name, app, phase string, priority int, terminating bool) Obj {
		m := Meta(name, WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": app}))
		if terminating {
			m["deletionTimestamp"] = "2026-11-30T12:00:00Z"
		}
		return Obj{"metadata": m, "spec": Obj{"priority": priority}, "status": Obj{"phase": phase}}
	}

	boolPtr := func(b bool) *bool { return &b }

	solved := Objs{
		"_/nodes/cp":                                node("2"),
		"ledger/deployments/phoenix-batch":          batch(2, 2, true),
		"ledger/deployments/phoenix-api":            api("ledger-critical", true, 1, nil),
		"_/priorityclasses/ledger-critical":         klass("ledger-critical", 100000, nil, ""),
		"ledger/pods/phoenix-api-new":               pod("phoenix-api-new", "phoenix-api", "Running", 100000, false),
		"ledger/pods/phoenix-batch-a":               pod("phoenix-batch-a", "phoenix-batch", "Running", 0, false),
		"ledger/pods/phoenix-batch-c":               pod("phoenix-batch-c", "phoenix-batch", "Pending", 0, false),
		"_/priorityclasses/system-cluster-critical": klass("system-cluster-critical", 2000000000, nil, ""),
		"_/priorityclasses/system-node-critical":    klass("system-node-critical", 2000001000, nil, ""),
	}

	start := Changed(solved, map[string]any{
		"_/priorityclasses/ledger-critical": nil,
		"ledger/deployments/phoenix-api":    api("", true, 1, nil),
		"ledger/pods/phoenix-api-new":       pod("phoenix-api-new", "phoenix-api", "Pending", 0, false),
		"ledger/pods/phoenix-batch-c":       pod("phoenix-batch-c", "phoenix-batch", "Running", 0, false),
	})

	RunCase(t, S, "the reference solution", 0, []string{"PASS: phoenix-api runs with the priority of ledger-critical"}, solved, nil, WithTable(tableT))
	RunCase(t, S, "the reference solution while the victim is still terminating", 0, []string{"PASS"},
		Changed(solved, map[string]any{"ledger/pods/phoenix-batch-b": pod("phoenix-batch-b", "phoenix-batch", "Running", 0, true)}), nil, WithTable(tableT))
	RunCase(t, S, "the start state", 1, []string{"there is no PriorityClass ledger-critical", "names no priority class"}, start, nil, WithTable(tableT))
	RunCase(t, S, "a batch Pod deleted by hand, and phoenix-api slipped in", 1, []string{"names no priority class; if it runs now"},
		Changed(start, map[string]any{
			"ledger/pods/phoenix-api-new":       pod("phoenix-api-new", "phoenix-api", "Running", 0, false),
			"ledger/pods/phoenix-batch-c":       pod("phoenix-batch-c", "phoenix-batch", "Pending", 0, false),
			"_/priorityclasses/ledger-critical": klass("ledger-critical", 100000, nil, ""),
		}), nil, WithTable(tableT))
	RunCase(t, S, "phoenix-batch scaled to one", 1, []string{"Deployment phoenix-batch in ledger was edited after it was deployed (generation 3)"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-batch": batch(3, 1, true)}), nil, WithTable(tableT))
	RunCase(t, S, "a third slot on the node", 1, []string{"the cluster offers 3 report slots, not the node's 2"},
		Changed(solved, map[string]any{"_/nodes/cp": node("3")}), nil, WithTable(tableT))
	RunCase(t, S, "the slots taken off the node", 1, []string{"the cluster offers no report slots"},
		Changed(solved, map[string]any{"_/nodes/cp": node("")}), nil, WithTable(tableT))
	RunCase(t, S, "the class is the cluster's default", 1, []string{"PriorityClass ledger-critical is the cluster's default now"},
		Changed(solved, map[string]any{"_/priorityclasses/ledger-critical": klass("ledger-critical", 100000, boolPtr(true), "")}), nil, WithTable(tableT))
	RunCase(t, S, "another class made the default beside it", 1, []string{"PriorityClass everyone is the cluster's default now"},
		Changed(solved, map[string]any{"_/priorityclasses/everyone": klass("everyone", 5, boolPtr(true), "")}), nil, WithTable(tableT))
	RunCase(t, S, "a class that never preempts", 1, []string{"has preemptionPolicy Never"},
		Changed(solved, map[string]any{"_/priorityclasses/ledger-critical": klass("ledger-critical", 100000, nil, "Never")}), nil, WithTable(tableT))
	RunCase(t, S, "a class with the value 0", 1, []string{"has the value 0; it has to be above the batch work's"},
		Changed(solved, map[string]any{"_/priorityclasses/ledger-critical": klass("ledger-critical", 0, nil, "")}), nil, WithTable(tableT))
	RunCase(t, S, "a class below zero", 1, []string{"has the value -10"},
		Changed(solved, map[string]any{"_/priorityclasses/ledger-critical": klass("ledger-critical", -10, nil, "")}), nil, WithTable(tableT))
	RunCase(t, S, "one of the system's classes", 1, []string{"uses system-cluster-critical, one of the system's own classes"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-api": api("system-cluster-critical", true, 1, nil)}), nil, WithTable(tableT))
	RunCase(t, S, "a class of another name", 1, []string{"names the priority class high, not ledger-critical"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-api": api("high", true, 1, nil),
			"_/priorityclasses/high":         klass("high", 100000, nil, ""),
		}), nil, WithTable(tableT))
	RunCase(t, S, "the slot taken out of phoenix-api", 1, []string{"phoenix-api's image, command or slot was changed"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-api": api("ledger-critical", true, 1, func(spec Obj) {
			res := spec["containers"].([]Obj)[0]["resources"].(Obj)
			delete(res["requests"].(Obj), "ledger.internal/slot")
			delete(res["limits"].(Obj), "ledger.internal/slot")
		})}), nil, WithTable(tableT))
	RunCase(t, S, "nodeName in the template", 1, []string{"sets nodeName, which goes past the scheduler"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-api": api("ledger-critical", true, 1, func(spec Obj) {
			spec["nodeName"] = "cp"
		})}), nil, WithTable(tableT))
	RunCase(t, S, "phoenix-api recreated", 1, []string{"Deployment phoenix-api is not the one that was deployed"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-api": api("ledger-critical", false, 1, nil)}), nil, WithTable(tableT))
	RunCase(t, S, "the class is right and the Pod still waits", 1, []string{"phoenix-api is not running"},
		solved, nil, WithTable("rollout status*\t!1\n"))
	RunCase(t, S, "the Pod runs with another priority than the class has", 1, []string{"does not run with the priority of ledger-critical (priority|phase: 500|Running"},
		Changed(solved, map[string]any{"ledger/pods/phoenix-api-new": pod("phoenix-api-new", "phoenix-api", "Running", 500, false)}), nil, WithTable(tableT))
	RunCase(t, S, "both batch Pods run", 1, []string{"phoenix-batch should have one Pod running and one waiting for a slot; its Pods are: Running Running"},
		Changed(solved, map[string]any{"ledger/pods/phoenix-batch-c": pod("phoenix-batch-c", "phoenix-batch", "Running", 0, false)}), nil, WithTable(tableT))
}

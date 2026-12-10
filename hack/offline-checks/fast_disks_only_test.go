package offlinechecks

import (
	"fmt"
	"maps"
	"testing"
)

func TestFastDisksOnly(t *testing.T) {
	t.Parallel()

	const (
		S      = "k8s/scheduling/fast-disks-only"
		tableT = "rollout status*\t\n"
		layout = "w1=ssd/ w2=ssd/firmware "
		disk   = "ledger.internal/disk"
		q      = "ledger.internal/quarantine"
	)

	ssd := Obj{"key": disk, "operator": "In", "values": []string{"ssd"}}
	noq := Obj{"key": q, "operator": "DoesNotExist"}

	node := func(name, diskVal, quarantine string, controlPlane, cordoned bool, taints []string) Obj {
		labels := map[string]string{"kubernetes.io/hostname": name}
		if diskVal != "" {
			labels[disk] = diskVal
		}
		if quarantine != "" {
			labels[q] = quarantine
		}
		if controlPlane {
			labels["node-role.kubernetes.io/control-plane"] = ""
		}
		spec := Obj{}
		allTaints := append([]string(nil), taints...)
		if cordoned {
			spec["unschedulable"] = true
			allTaints = append(allTaints, "node.kubernetes.io/unschedulable")
		}
		if len(allTaints) > 0 {
			ts := make([]Obj, 0, len(allTaints))
			for _, tk := range allTaints {
				ts = append(ts, Obj{"key": tk, "effect": "NoSchedule"})
			}
			spec["taints"] = ts
		}
		return Obj{"metadata": Meta(name, WithoutNonce(), WithLabels(labels)), "spec": spec}
	}

	required := func(terms ...Obj) Obj {
		return Obj{"nodeAffinity": Obj{"requiredDuringSchedulingIgnoredDuringExecution": Obj{"nodeSelectorTerms": terms}}}
	}

	deploy := func(affinity Obj, nonce bool, replicas int, edit func(Obj)) Obj {
		opts := []MetaOpt{WithNS("ledger"), WithGen(3), WithLabels(map[string]string{"app": "phoenix-archive"})}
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
				"name":  "server",
				"image": "registry.k8s.io/e2e-test-images/agnhost:2.57",
				"args":  []string{"netexec", "--http-port=8080"},
				"ports": []Obj{{"name": "http", "containerPort": 8080}},
				"readinessProbe": Obj{
					"httpGet":       Obj{"path": "/healthz", "port": 8080},
					"periodSeconds": 5,
				},
				"resources": Obj{
					"requests": Obj{"cpu": "10m", "memory": "32Mi"},
					"limits":   Obj{"cpu": "200m", "memory": "128Mi"},
				},
				"securityContext": Obj{
					"allowPrivilegeEscalation": false,
					"readOnlyRootFilesystem":   true,
					"capabilities":             Obj{"drop": []string{"ALL"}},
				},
			}},
		}
		if affinity != nil {
			podSpec["affinity"] = affinity
		}
		if edit != nil {
			edit(podSpec)
		}
		return Obj{
			"apiVersion": "apps/v1",
			"kind":       "Deployment",
			"metadata":   Meta("phoenix-archive", opts...),
			"spec": Obj{
				"replicas": replicas,
				"selector": Obj{"matchLabels": map[string]string{"app": "phoenix-archive"}},
				"template": Obj{
					"metadata": Obj{"labels": map[string]string{"app": "phoenix-archive"}},
					"spec":     podSpec,
				},
			},
			"status": Obj{"replicas": replicas, "updatedReplicas": replicas, "availableReplicas": replicas},
		}
	}

	pods := func(nodes []string, terminating []string) Objs {
		out := Objs{}
		for i, n := range nodes {
			name := fmt.Sprintf("a-%d", i)
			out["ledger/pods/"+name] = Obj{
				"metadata": Meta(name, WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": "phoenix-archive"})),
				"spec":     Obj{"nodeName": n},
			}
		}
		for i, n := range terminating {
			name := fmt.Sprintf("old-%d", i)
			m := Meta(name, WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": "phoenix-archive"}))
			m["deletionTimestamp"] = "2026-11-30T12:00:00Z"
			out["ledger/pods/"+name] = Obj{"metadata": m, "spec": Obj{"nodeName": n}}
		}
		return out
	}

	state := func(dep Obj, placed Objs, nodes Objs) Objs {
		s := Objs{
			"_/namespaces/ledger": {
				"metadata": Meta("ledger", WithAnnotations(map[string]string{
					"ledger.internal/layout": SHA256Hex(Nonce + ":" + layout),
				})),
			},
			"_/nodes/cp":                         node("cp", "", "", true, false, []string{"node-role.kubernetes.io/control-plane"}),
			"_/nodes/w1":                         node("w1", "ssd", "", false, false, nil),
			"_/nodes/w2":                         node("w2", "ssd", "firmware", false, false, nil),
			"ledger/deployments/phoenix-archive": dep,
		}
		maps.Copy(s, placed)
		maps.Copy(s, nodes)
		return s
	}

	good := pods([]string{"w1", "w1", "w1"}, nil)
	rule := required(Obj{"matchExpressions": []Obj{ssd, noq}})

	RunCase(t, S, "the reference solution", 0,
		[]string{"PASS: phoenix-archive requires a fast disk and no quarantine in one node affinity term, and its three replicas run on w1"},
		state(deploy(rule, true, 3, nil), good, nil), nil, WithTable(tableT))
	RunCase(t, S, "the expressions in the other order", 0, []string{"PASS"},
		state(deploy(required(Obj{"matchExpressions": []Obj{noq, ssd}}), true, 3, nil), good, nil), nil, WithTable(tableT))
	RunCase(t, S, "the reference solution beside a Pod that is terminating on w2", 0, []string{"PASS"},
		state(deploy(rule, true, 3, nil), pods([]string{"w1", "w1", "w1"}, []string{"w2"}), nil), nil, WithTable(tableT))
	RunCase(t, S, "the start state", 1, []string{"has no required node affinity"},
		state(deploy(nil, true, 3, nil), pods([]string{"w2", "w2", "w2"}, nil), nil), nil, WithTable(tableT))
	RunCase(t, S, "Pods deleted until they landed on w1, no rule", 1, []string{"has no required node affinity"},
		state(deploy(nil, true, 3, nil), good, nil), nil, WithTable(tableT))
	RunCase(t, S, "preferred instead of required", 1, []string{"only prefers nodes"},
		state(deploy(Obj{"nodeAffinity": Obj{"preferredDuringSchedulingIgnoredDuringExecution": []Obj{
			{"weight": 100, "preference": Obj{"matchExpressions": []Obj{ssd, noq}}},
		}}}, true, 3, nil), good, nil), nil, WithTable(tableT))
	RunCase(t, S, "two terms", 1, []string{"more than one nodeSelectorTerm; terms are alternatives"},
		state(deploy(required(Obj{"matchExpressions": []Obj{ssd}}, Obj{"matchExpressions": []Obj{noq}}), true, 3, nil), good, nil), nil, WithTable(tableT))
	RunCase(t, S, "NotIn with today's value", 1, []string{"excludes one value of ledger.internal/quarantine (NotIn)"},
		state(deploy(required(Obj{"matchExpressions": []Obj{ssd, {"key": q, "operator": "NotIn", "values": []string{"firmware"}}}}), true, 3, nil), good, nil), nil, WithTable(tableT))
	RunCase(t, S, "the disk only", 1, []string{"does not say that the label ledger.internal/quarantine must be absent"},
		state(deploy(required(Obj{"matchExpressions": []Obj{ssd}}), true, 3, nil), pods([]string{"w1", "w2", "w1"}, nil), nil), nil, WithTable(tableT))
	RunCase(t, S, "the quarantine only", 1, []string{"does not require ledger.internal/disk to be ssd"},
		state(deploy(required(Obj{"matchExpressions": []Obj{noq}}), true, 3, nil), good, nil), nil, WithTable(tableT))
	RunCase(t, S, "the hostname in the rule", 1, []string{"names a node (kubernetes.io/hostname)"},
		state(deploy(required(Obj{"matchExpressions": []Obj{{"key": "kubernetes.io/hostname", "operator": "In", "values": []string{"w1"}}}}), true, 3, nil), good, nil), nil, WithTable(tableT))
	RunCase(t, S, "a third expression", 1, []string{"has more expressions than the two that were asked for"},
		state(deploy(required(Obj{"matchExpressions": []Obj{ssd, noq, {"key": "zone", "operator": "Exists"}}}), true, 3, nil), good, nil), nil, WithTable(tableT))
	RunCase(t, S, "matchFields with the node's name", 1, []string{"matches on node fields (matchFields)"},
		state(deploy(required(Obj{"matchExpressions": []Obj{ssd, noq}, "matchFields": []Obj{{"key": "metadata.name", "operator": "In", "values": []string{"w1"}}}}), true, 3, nil), good, nil), nil, WithTable(tableT))
	RunCase(t, S, "a nodeSelector for the disk beside the rule", 1, []string{"has a nodeSelector"},
		state(deploy(required(Obj{"matchExpressions": []Obj{noq}}), true, 3, func(spec Obj) {
			spec["nodeSelector"] = map[string]string{disk: "ssd"}
		}), good, nil), nil, WithTable(tableT))
	RunCase(t, S, "nodeName", 1, []string{"sets nodeName"},
		state(deploy(rule, true, 3, func(spec Obj) {
			spec["nodeName"] = "w1"
		}), good, nil), nil, WithTable(tableT))
	RunCase(t, S, "the quarantine label taken off", 1, []string{"the workers' labels were changed (now, as name=disk/quarantine: w1=ssd/ w2=ssd/)"},
		state(deploy(rule, true, 3, nil), good, Objs{"_/nodes/w2": node("w2", "ssd", "", false, false, nil)}), nil, WithTable(tableT))
	RunCase(t, S, "the quarantined node cordoned", 1, []string{"node w2 is cordoned"},
		state(deploy(rule, true, 3, nil), good, Objs{"_/nodes/w2": node("w2", "ssd", "firmware", false, true, nil)}), nil,
		WithTable(tableT), WithNotText("carries the taint"))
	RunCase(t, S, "the quarantined node tainted", 1, []string{"node w2 carries the taint ledger.internal/quarantine"},
		state(deploy(rule, true, 3, nil), good, Objs{"_/nodes/w2": node("w2", "ssd", "firmware", false, false, []string{q})}), nil, WithTable(tableT))
	RunCase(t, S, "a taint of the node controller's own is nobody's fault", 0, []string{"PASS"},
		state(deploy(rule, true, 3, nil), good, Objs{"_/nodes/w2": node("w2", "ssd", "firmware", false, false, []string{"node.kubernetes.io/memory-pressure"})}), nil, WithTable(tableT))
	RunCase(t, S, "the rule is right and a replica still runs on w2", 1, []string{"replicas run on w1:2 w2:1 (node:count); all three belong on w1"},
		state(deploy(rule, true, 3, nil), pods([]string{"w1", "w2", "w1"}, nil), nil), nil, WithTable(tableT))
	RunCase(t, S, "scaled to one", 1, []string{"was scaled to 1 replicas"},
		state(deploy(rule, true, 1, nil), pods([]string{"w1"}, nil), nil), nil, WithTable(tableT))
	RunCase(t, S, "another image", 1, []string{"image or arguments were changed"},
		state(deploy(rule, true, 3, func(spec Obj) {
			spec["containers"].([]Obj)[0]["image"] = "registry.k8s.io/e2e-test-images/agnhost:2.40"
		}), good, nil), nil, WithTable(tableT))
	RunCase(t, S, "recreated", 1, []string{"is not the one that was deployed"},
		state(deploy(rule, false, 3, nil), good, nil), nil, WithTable(tableT))
	RunCase(t, S, "the rollout has not finished", 1, []string{"the rollout of phoenix-archive has not finished"},
		state(deploy(rule, true, 3, nil), good, nil), nil, WithTable("rollout status*\t!1\n"))
	RunCase(t, S, "an expression that sorts before the two", 1, []string{"has more expressions than the two that were asked for"},
		state(deploy(required(Obj{"matchExpressions": []Obj{ssd, noq, {"key": "arch", "operator": "In", "values": []string{"amd64"}}}}), true, 3, nil), good, nil), nil, WithTable(tableT))
	RunCase(t, S, "something else entirely", 1, []string{"must have exactly two expressions"},
		state(deploy(required(Obj{"matchExpressions": []Obj{{"key": "ledger.internal/disk", "operator": "NotIn", "values": []string{"hdd"}}}}), true, 3, nil), good, nil), nil, WithTable(tableT))
}

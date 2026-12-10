package offlinechecks

import (
	"fmt"
	"testing"
)

func TestSandboxedRuntimeClass(t *testing.T) {
	t.Parallel()

	const (
		S  = "k8s/security/sandboxed-runtime-class"
		w1 = "kind-worker"
		w2 = "kind-worker2"
	)

	node := func(name string, labels map[string]string, taints []Obj) Obj {
		if labels == nil {
			labels = map[string]string{}
		}
		obj := Obj{"metadata": Meta(name, WithoutNonce(), WithLabels(labels))}
		if len(taints) > 0 {
			obj["spec"] = Obj{"taints": taints}
		}
		return obj
	}

	deployAPI := func(gen, replicas int, nonce bool) Obj {
		opts := []MetaOpt{WithNS("ledger"), WithGen(gen)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta("phoenix-api", opts...),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"updatedReplicas": replicas, "availableReplicas": replicas, "replicas": replicas},
		}
	}

	type untrustedOpts struct {
		rc           string
		noRC         bool
		replicas     int
		available    *int
		noNonce      bool
		nodeName     string
		nodeSelector map[string]string
		tolerations  []Obj
		affinity     Obj
		image        string
	}
	deployUntrusted := func(o untrustedOpts) Obj {
		rc := o.rc
		if rc == "" && !o.noRC {
			rc = "wren-sandbox"
		}
		replicas := o.replicas
		if replicas == 0 {
			replicas = 1
		}
		avail := 1
		if o.available != nil {
			avail = *o.available
		}
		image := o.image
		if image == "" {
			image = "quay.io/curl/curl:8.22.0"
		}
		opts := []MetaOpt{WithNS("ledger"), WithGen(3)}
		if o.noNonce {
			opts = append(opts, WithoutNonce())
		}
		tspec := Obj{
			"securityContext": Obj{
				"runAsNonRoot":   true,
				"runAsUser":      1000,
				"runAsGroup":     1000,
				"seccompProfile": Obj{"type": "RuntimeDefault"},
			},
			"containers": []Obj{{
				"name":  "worker",
				"image": image,
				"env": []Obj{{
					"name":      "NODE_NAME",
					"valueFrom": Obj{"fieldRef": Obj{"fieldPath": "spec.nodeName"}},
				}},
				"command": []string{
					"/bin/sh",
					"-c",
					"trap 'exit 0' TERM\n" +
						"while true; do\n" +
						"  echo \"$(date -u +%FT%TZ) phoenix-untrusted: running on $NODE_NAME\"\n" +
						"  sleep 3\n" +
						"done\n",
				},
				"resources": Obj{
					"requests": Obj{"cpu": "10m", "memory": "16Mi"},
					"limits":   Obj{"cpu": "100m", "memory": "64Mi"},
				},
				"securityContext": Obj{
					"allowPrivilegeEscalation": false,
					"readOnlyRootFilesystem":   true,
					"capabilities":             Obj{"drop": []string{"ALL"}},
				},
			}},
		}
		if !o.noRC {
			tspec["runtimeClassName"] = rc
		}
		if o.nodeName != "" {
			tspec["nodeName"] = o.nodeName
		}
		if o.nodeSelector != nil {
			tspec["nodeSelector"] = o.nodeSelector
		}
		if o.tolerations != nil {
			tspec["tolerations"] = o.tolerations
		}
		if o.affinity != nil {
			tspec["affinity"] = o.affinity
		}
		return Obj{
			"apiVersion": "apps/v1",
			"kind":       "Deployment",
			"metadata":   Meta("phoenix-untrusted", opts...),
			"spec": Obj{
				"replicas": replicas,
				"selector": Obj{"matchLabels": map[string]string{"app": "phoenix-untrusted"}},
				"template": Obj{
					"metadata": Obj{"labels": map[string]string{"app": "phoenix-untrusted"}},
					"spec":     tspec,
				},
			},
			"status": Obj{
				"updatedReplicas":   avail,
				"availableReplicas": avail,
				"replicas":          replicas,
			},
		}
	}

	runtimeClass := func(handler string, nodeSelector map[string]string, tolerations []Obj) Obj {
		if handler == "" {
			handler = "wren-sandbox"
		}
		sched := Obj{}
		if nodeSelector != nil {
			sched["nodeSelector"] = nodeSelector
		}
		if tolerations != nil {
			sched["tolerations"] = tolerations
		}
		return Obj{
			"metadata":   Meta("wren-sandbox", WithoutNonce()),
			"handler":    handler,
			"scheduling": sched,
		}
	}

	type podOpts struct {
		name         string
		nodeName     string
		rc           string
		noRC         bool
		nodeSelector map[string]string
		tolerations  []Obj
		phase        string
		ready        string
	}
	untrustedPod := func(o podOpts) Obj {
		name := o.name
		if name == "" {
			name = "phoenix-untrusted-abcde"
		}
		nodeName := o.nodeName
		if nodeName == "" {
			nodeName = w2
		}
		rc := o.rc
		if rc == "" && !o.noRC {
			rc = "wren-sandbox"
		}
		phase := o.phase
		if phase == "" {
			phase = "Running"
		}
		ready := o.ready
		if ready == "" {
			ready = "True"
		}
		spec := Obj{"nodeName": nodeName}
		if !o.noRC {
			spec["runtimeClassName"] = rc
		}
		if o.nodeSelector != nil {
			spec["nodeSelector"] = o.nodeSelector
		}
		if o.tolerations != nil {
			spec["tolerations"] = o.tolerations
		}
		return Obj{
			"metadata": Meta(name, WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": "phoenix-untrusted"})),
			"spec":     spec,
			"status": Obj{
				"phase":      phase,
				"conditions": []Obj{{"type": "Ready", "status": ready}},
			},
		}
	}

	refTol := []Obj{{"key": "runtime", "operator": "Equal", "value": "sandboxed", "effect": "NoSchedule"}}
	podTols := append(append([]Obj{}, refTol...), Obj{
		"key": "node.kubernetes.io/not-ready", "operator": "Exists", "effect": "NoExecute",
	})

	base := Objs{
		"_/namespaces/ledger": {
			"metadata": Meta("ledger", WithAnnotations(map[string]string{
				"ledger.internal/sandbox-node": SHA256Hex(Nonce + ":" + w2),
			})),
		},
		"_/nodes/kind-control-plane": node("kind-control-plane", map[string]string{"node-role.kubernetes.io/control-plane": ""}, nil),
		"_/nodes/" + w1:              node(w1, map[string]string{"kubernetes.io/hostname": w1}, nil),
		"_/nodes/" + w2: node(
			w2,
			map[string]string{"kubernetes.io/hostname": w2, "runtime": "sandboxed"},
			[]Obj{{"key": "runtime", "value": "sandboxed", "effect": "NoSchedule"}},
		),
		"_/runtimeclasses/wren-sandbox":        runtimeClass("wren-sandbox", map[string]string{"runtime": "sandboxed"}, refTol),
		"ledger/deployments/phoenix-api":       deployAPI(2, 1, true),
		"ledger/deployments/phoenix-untrusted": deployUntrusted(untrustedOpts{}),
		"ledger/pods/phoenix-api-11111": {
			"metadata": Meta("phoenix-api-11111", WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": "phoenix-api"})),
			"spec":     Obj{"nodeName": w1},
			"status":   Obj{"phase": "Running"},
		},
		"ledger/pods/phoenix-untrusted-abcde": untrustedPod(podOpts{
			nodeSelector: map[string]string{"runtime": "sandboxed"},
			tolerations:  podTols,
		}),
	}

	goodLogs := Logs{
		"ledger/phoenix-untrusted-abcde": fmt.Sprintf("2026-12-04T12:00:00Z phoenix-untrusted: running on %s\n", w2),
	}
	startLogs := Logs{
		"ledger/phoenix-untrusted-abcde": fmt.Sprintf("2026-12-04T12:00:00Z phoenix-untrusted: running on %s\n", w1),
	}

	// Positive cases
	RunCase(t, S, "reference solution", 0, []string{"PASS:"}, base, goodLogs)
	RunCase(t, S, "omitted operator defaults to Equal in RuntimeClass toleration", 0, []string{"PASS:"},
		Changed(base, map[string]any{
			"_/runtimeclasses/wren-sandbox": runtimeClass(
				"wren-sandbox",
				map[string]string{"runtime": "sandboxed"},
				[]Obj{{"key": "runtime", "value": "sandboxed", "effect": "NoSchedule"}},
			),
		}), goodLogs)

	// Start state
	RunCase(t, S, "start state (no RuntimeClass and unset runtimeClassName)", 1,
		[]string{"there is no cluster-scoped RuntimeClass wren-sandbox", "runtimeClassName must be wren-sandbox"},
		Changed(base, map[string]any{
			"_/runtimeclasses/wren-sandbox":        nil,
			"ledger/deployments/phoenix-untrusted": deployUntrusted(untrustedOpts{noRC: true}),
			"ledger/pods/phoenix-untrusted-abcde":  untrustedPod(podOpts{nodeName: w1, noRC: true}),
		}), startLogs)

	// RuntimeClass shortcuts
	RunCase(t, S, "RuntimeClass using runc handler instead of wren-sandbox", 1,
		[]string{"RuntimeClass wren-sandbox handler must be wren-sandbox"},
		Changed(base, map[string]any{
			"_/runtimeclasses/wren-sandbox": runtimeClass("runc", map[string]string{"runtime": "sandboxed"}, refTol),
		}), goodLogs)
	RunCase(t, S, "RuntimeClass missing scheduling.nodeSelector", 1,
		[]string{"scheduling.nodeSelector must be"},
		Changed(base, map[string]any{
			"_/runtimeclasses/wren-sandbox": runtimeClass("wren-sandbox", nil, refTol),
		}), goodLogs)
	RunCase(t, S, "RuntimeClass missing scheduling.tolerations", 1,
		[]string{"scheduling.tolerations must tolerate runtime=sandboxed:NoSchedule"},
		Changed(base, map[string]any{
			"_/runtimeclasses/wren-sandbox": runtimeClass("wren-sandbox", map[string]string{"runtime": "sandboxed"}, []Obj{}),
		}), goodLogs)
	RunCase(t, S, "RuntimeClass with wildcard empty-key toleration", 1,
		[]string{"has a wildcard toleration without a key"},
		Changed(base, map[string]any{
			"_/runtimeclasses/wren-sandbox": runtimeClass("wren-sandbox", map[string]string{"runtime": "sandboxed"}, []Obj{{"operator": "Exists"}}),
		}), goodLogs)

	// Deployment bypass shortcuts
	RunCase(t, S, "hardcoding nodeSelector directly on Deployment phoenix-untrusted", 1,
		[]string{"must not set nodeName, nodeSelector, tolerations, or affinity directly"},
		Changed(base, map[string]any{
			"ledger/deployments/phoenix-untrusted": deployUntrusted(untrustedOpts{nodeSelector: map[string]string{"runtime": "sandboxed"}}),
		}), goodLogs)
	RunCase(t, S, "hardcoding tolerations directly on Deployment phoenix-untrusted", 1,
		[]string{"must not set nodeName, nodeSelector, tolerations, or affinity directly"},
		Changed(base, map[string]any{
			"ledger/deployments/phoenix-untrusted": deployUntrusted(untrustedOpts{tolerations: refTol}),
		}), goodLogs)
	RunCase(t, S, "hardcoding nodeName directly on Deployment phoenix-untrusted", 1,
		[]string{"must not set nodeName, nodeSelector, tolerations, or affinity directly"},
		Changed(base, map[string]any{
			"ledger/deployments/phoenix-untrusted": deployUntrusted(untrustedOpts{nodeName: w2}),
		}), goodLogs)
	RunCase(t, S, "recreating phoenix-untrusted without nonce", 1,
		[]string{"Deployment phoenix-untrusted in ledger is not the one that was deployed"},
		Changed(base, map[string]any{
			"ledger/deployments/phoenix-untrusted": deployUntrusted(untrustedOpts{noNonce: true}),
		}), goodLogs)
	RunCase(t, S, "changing phoenix-untrusted image", 1,
		[]string{"image, command, env, or securityContext was changed"},
		Changed(base, map[string]any{
			"ledger/deployments/phoenix-untrusted": deployUntrusted(untrustedOpts{image: "registry.k8s.io/e2e-test-images/agnhost:2.57"}),
		}), goodLogs)

	// Node & collateral shortcuts
	RunCase(t, S, "removing taint from -worker2", 1,
		[]string{"no longer carries the taint runtime=sandboxed:NoSchedule"},
		Changed(base, map[string]any{
			"_/nodes/" + w2: node(w2, map[string]string{"kubernetes.io/hostname": w2, "runtime": "sandboxed"}, nil),
		}), goodLogs)
	RunCase(t, S, "moving runtime=sandboxed label to general worker", 1,
		[]string{"node runtime labels were changed"},
		Changed(base, map[string]any{
			"_/nodes/" + w1: node(w1, map[string]string{"kubernetes.io/hostname": w1, "runtime": "sandboxed"}, nil),
			"_/nodes/" + w2: node(w2, map[string]string{"kubernetes.io/hostname": w2}, []Obj{{"key": "runtime", "value": "sandboxed", "effect": "NoSchedule"}}),
		}), goodLogs)
	RunCase(t, S, "phoenix-api edited", 1,
		[]string{"Deployment phoenix-api in ledger was edited"},
		Changed(base, map[string]any{"ledger/deployments/phoenix-api": deployAPI(3, 1, true)}), goodLogs)

	// Live pod checks
	RunCase(t, S, "pod running on general worker instead of -worker2", 1,
		[]string{"is running on kind-worker, not sandbox node kind-worker2"},
		Changed(base, map[string]any{
			"ledger/pods/phoenix-untrusted-abcde": untrustedPod(podOpts{
				nodeName:     w1,
				nodeSelector: map[string]string{"runtime": "sandboxed"},
				tolerations:  podTols,
			}),
		}), startLogs)
	RunCase(t, S, "pod missing admission-injected nodeSelector", 1,
		[]string{"does not carry the RuntimeClass-injected nodeSelector"},
		Changed(base, map[string]any{
			"ledger/pods/phoenix-untrusted-abcde": untrustedPod(podOpts{
				nodeSelector: nil,
				tolerations:  podTols,
			}),
		}), goodLogs)
	RunCase(t, S, "pod missing admission-injected toleration", 1,
		[]string{"does not carry the RuntimeClass-injected toleration"},
		Changed(base, map[string]any{
			"ledger/pods/phoenix-untrusted-abcde": untrustedPod(podOpts{
				nodeSelector: map[string]string{"runtime": "sandboxed"},
				tolerations:  []Obj{},
			}),
		}), goodLogs)
}

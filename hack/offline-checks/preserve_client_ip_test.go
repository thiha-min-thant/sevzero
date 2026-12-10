package offlinechecks

import (
	"fmt"
	"strings"
	"testing"
)

func TestPreserveClientIP(t *testing.T) {
	t.Parallel()

	const (
		S    = "k8s/networking/preserve-client-ip"
		cpIP = "172.18.0.2"
		w1   = "kind-worker"
		w2   = "kind-worker2"
	)

	node := func(name string, controlPlane, unschedulable bool) Obj {
		labels := map[string]string{"kubernetes.io/hostname": name}
		if controlPlane {
			labels["node-role.kubernetes.io/control-plane"] = ""
		}
		spec := Obj{}
		if unschedulable {
			spec["unschedulable"] = true
		}
		return Obj{"metadata": Meta(name, WithoutNonce(), WithLabels(labels)), "spec": spec}
	}

	deploy := func(name string, replicas, generation int, nonce bool, created string) Obj {
		opts := []MetaOpt{WithNS("ledger"), WithGen(generation), WithLabels(map[string]string{"app": name})}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		m := Meta(name, opts...)
		m["creationTimestamp"] = created
		return Obj{"metadata": m, "spec": Obj{"replicas": replicas}}
	}

	type svcOpts struct {
		noNonce    bool
		created    string
		svcType    string
		selector   map[string]string
		targetPort any
		nodePort   int
		extPolicy  string
		intPolicy  string
		affinity   string
	}
	svc := func(o svcOpts) Obj {
		if o.created == "" {
			o.created = "2026-12-03T12:00:01Z"
		}
		if o.svcType == "" {
			o.svcType = "NodePort"
		}
		if o.selector == nil {
			o.selector = map[string]string{"app": "phoenix-api"}
		}
		if o.targetPort == nil {
			o.targetPort = 8080
		}
		if o.nodePort == 0 {
			o.nodePort = 30080
		}
		if o.extPolicy == "" {
			o.extPolicy = "Local"
		}
		if o.intPolicy == "" {
			o.intPolicy = "Cluster"
		}
		if o.affinity == "" {
			o.affinity = "None"
		}
		opts := []MetaOpt{WithNS("ledger")}
		if o.noNonce {
			opts = append(opts, WithoutNonce())
		}
		m := Meta("phoenix-api", opts...)
		m["creationTimestamp"] = o.created
		return Obj{
			"metadata": m,
			"spec": Obj{
				"type":     o.svcType,
				"selector": o.selector,
				"ports": []Obj{{
					"name":       "http",
					"protocol":   "TCP",
					"port":       8080,
					"targetPort": o.targetPort,
					"nodePort":   o.nodePort,
				}},
				"externalTrafficPolicy": o.extPolicy,
				"internalTrafficPolicy": o.intPolicy,
				"sessionAffinity":       o.affinity,
			},
		}
	}

	pod := func(name, app, nodeName, phase, hostIP string, terminating bool) Obj {
		if phase == "" {
			phase = "Running"
		}
		if hostIP == "" {
			hostIP = "172.18.0.3"
		}
		m := Meta(name, WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": app}))
		if terminating {
			m["deletionTimestamp"] = "2026-12-03T12:01:00Z"
		}
		return Obj{
			"metadata": m,
			"spec":     Obj{"nodeName": nodeName},
			"status":   Obj{"phase": phase, "hostIP": hostIP},
		}
	}

	logLines := func(w1Val, w2Val string, count int) string {
		var b strings.Builder
		for i := range count {
			fmt.Fprintf(&b, "2026-12-03T12:01:0%dZ from=%s %s=%s %s=%s\n", i, cpIP, w1, w1Val, w2, w2Val)
		}
		return b.String()
	}

	baseObjs := Objs{
		"_/nodes/kind-control-plane":     node("kind-control-plane", true, false),
		"_/nodes/" + w1:                  node(w1, false, false),
		"_/nodes/" + w2:                  node(w2, false, false),
		"ledger/deployments/phoenix-api": deploy("phoenix-api", 1, 2, true, "2026-12-03T12:00:00Z"),
		"ledger/deployments/wren-probe":  deploy("wren-probe", 1, 2, true, "2026-12-03T12:00:05Z"),
		"ledger/services/phoenix-api":    svc(svcOpts{}),
		"ledger/pods/phoenix-api-abc":    pod("phoenix-api-abc", "phoenix-api", w1, "Running", "172.18.0.3", false),
		"ledger/pods/wren-probe-xyz":     pod("wren-probe-xyz", "wren-probe", "kind-control-plane", "Running", cpIP, false),
	}
	baseLogs := Logs{
		"ledger/wren-probe-xyz": logLines(cpIP, "unreachable", 5),
	}

	RunCase(t, S, "the reference solution", 0,
		[]string{fmt.Sprintf("PASS: externalTrafficPolicy is Local on Service phoenix-api; %s preserves wren-probe's source IP (%s)", w1, cpIP)},
		baseObjs, baseLogs)
	RunCase(t, S, "named targetPort http", 0, []string{"PASS"},
		Changed(baseObjs, map[string]any{"ledger/services/phoenix-api": svc(svcOpts{targetPort: "http"})}), baseLogs)
	RunCase(t, S, "phoenix-api running on worker2 instead of worker1", 0, []string{"PASS"},
		Changed(baseObjs, map[string]any{"ledger/pods/phoenix-api-abc": pod("phoenix-api-abc", "phoenix-api", w2, "Running", "172.18.0.4", false)}),
		Logs{"ledger/wren-probe-xyz": logLines("unreachable", cpIP, 5)})
	RunCase(t, S, "terminating old phoenix-api pod ignored", 0, []string{"PASS"},
		Changed(baseObjs, map[string]any{"ledger/pods/phoenix-api-old": pod("phoenix-api-old", "phoenix-api", w2, "Running", "172.18.0.3", true)}),
		baseLogs)

	RunCase(t, S, "the start state (externalTrafficPolicy Cluster)", 1, []string{"externalTrafficPolicy is Cluster"},
		Changed(baseObjs, map[string]any{"ledger/services/phoenix-api": svc(svcOpts{extPolicy: "Cluster"})}),
		Logs{"ledger/wren-probe-xyz": logLines("10.244.1.1", "172.18.0.4", 5)})
	RunCase(t, S, "internalTrafficPolicy Local instead of externalTrafficPolicy", 1,
		[]string{"internalTrafficPolicy is Local, which applies to in-cluster"},
		Changed(baseObjs, map[string]any{"ledger/services/phoenix-api": svc(svcOpts{extPolicy: "Cluster", intPolicy: "Local"})}),
		Logs{"ledger/wren-probe-xyz": logLines("10.244.1.1", "172.18.0.4", 5)})
	RunCase(t, S, "both externalTrafficPolicy and internalTrafficPolicy set to Local", 1,
		[]string{"internalTrafficPolicy was changed to Local"},
		Changed(baseObjs, map[string]any{"ledger/services/phoenix-api": svc(svcOpts{extPolicy: "Local", intPolicy: "Local"})}),
		baseLogs)
	RunCase(t, S, "sessionAffinity ClientIP added", 1, []string{"has sessionAffinity ClientIP"},
		Changed(baseObjs, map[string]any{"ledger/services/phoenix-api": svc(svcOpts{affinity: "ClientIP"})}), baseLogs)
	RunCase(t, S, "Service recreated without nonce", 1, []string{"is not the one that was deployed"},
		Changed(baseObjs, map[string]any{"ledger/services/phoenix-api": svc(svcOpts{noNonce: true})}), baseLogs)
	RunCase(t, S, "Service recreated after setup with nonce copied", 1, []string{"was recreated after setup"},
		Changed(baseObjs, map[string]any{"ledger/services/phoenix-api": svc(svcOpts{created: "2026-12-03T12:00:10Z"})}), baseLogs)
	RunCase(t, S, "Service type changed to ClusterIP", 1, []string{"must stay NodePort"},
		Changed(baseObjs, map[string]any{"ledger/services/phoenix-api": svc(svcOpts{svcType: "ClusterIP"})}), baseLogs)
	RunCase(t, S, "Service selector changed", 1, []string{"selector must stay app=phoenix-api"},
		Changed(baseObjs, map[string]any{"ledger/services/phoenix-api": svc(svcOpts{selector: map[string]string{"app": "other"}})}), baseLogs)
	RunCase(t, S, "Service nodePort changed to 30081", 1, []string{"ports were changed"},
		Changed(baseObjs, map[string]any{"ledger/services/phoenix-api": svc(svcOpts{nodePort: 30081})}), baseLogs)
	RunCase(t, S, "phoenix-api Deployment edited", 1, []string{"Deployment phoenix-api in ledger was edited"},
		Changed(baseObjs, map[string]any{"ledger/deployments/phoenix-api": deploy("phoenix-api", 1, 3, true, "2026-12-03T12:00:00Z")}),
		baseLogs)
	RunCase(t, S, "phoenix-api scaled to 2", 1, []string{"was scaled to 2 replicas"},
		Changed(baseObjs, map[string]any{"ledger/deployments/phoenix-api": deploy("phoenix-api", 2, 2, true, "2026-12-03T12:00:00Z")}),
		baseLogs)
	RunCase(t, S, "wren-probe Deployment edited", 1, []string{"Deployment wren-probe in ledger was edited"},
		Changed(baseObjs, map[string]any{"ledger/deployments/wren-probe": deploy("wren-probe", 1, 3, true, "2026-12-03T12:00:05Z")}), baseLogs)
	RunCase(t, S, "worker2 cordoned", 1, []string{fmt.Sprintf("worker node %s is cordoned", w2)},
		Changed(baseObjs, map[string]any{"_/nodes/" + w2: node(w2, false, true)}), baseLogs)
	RunCase(t, S, "w1 still sees SNATted IP", 1, []string{"did not all preserve its address"},
		baseObjs, Logs{"ledger/wren-probe-xyz": logLines("10.244.1.1", "unreachable", 5)})
	RunCase(t, S, "w2 still answers instead of unreachable", 1, []string{"did not all preserve its address"},
		baseObjs, Logs{"ledger/wren-probe-xyz": logLines(cpIP, "172.18.0.4", 5)})
	RunCase(t, S, "only 4 of last 5 log lines preserved", 1, []string{"did not all preserve its address"},
		baseObjs, Logs{"ledger/wren-probe-xyz": logLines("10.244.1.1", "172.18.0.4", 1) + logLines(cpIP, "unreachable", 4)})
}

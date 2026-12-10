package offlinechecks

import (
	"fmt"
	"testing"
)

func TestEgressGateway(t *testing.T) {
	t.Parallel()

	const (
		S    = "k8s/networking/egress-gateway"
		cp   = "sev-test-control-plane"
		w1   = "sev-test-worker"
		w2   = "sev-test-worker2"
		w1IP = "172.18.0.3"
		w2IP = "172.18.0.4"
	)

	h := func(name string) string {
		return SHA256Hex(Nonce + ":" + name)
	}

	node := func(name, ip string, labels map[string]string) Obj {
		opts := []MetaOpt{WithoutNonce()}
		if len(labels) > 0 {
			opts = append(opts, WithLabels(labels))
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"status":   Obj{"addresses": []Obj{{"type": "InternalIP", "address": ip}}},
		}
	}

	deploy := func(name, ns string, gen, replicas, avail int, nonce bool) Obj {
		opts := []MetaOpt{WithNS(ns), WithGen(gen)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"availableReplicas": avail},
		}
	}

	pod := func(name, ns, app, nodeName string) Obj {
		return Obj{
			"metadata": Meta(name, WithNS(ns), WithoutNonce(), WithLabels(map[string]string{"app": app})),
			"spec":     Obj{"nodeName": nodeName},
		}
	}

	cegp := func(name string, cidrs []string, gwSel Obj) Obj {
		if name == "" {
			name = "reporter-egress"
		}
		if cidrs == nil {
			cidrs = []string{"198.51.100.50/32"}
		}
		if gwSel == nil {
			gwSel = Obj{"matchLabels": map[string]string{"role": "egress-gateway"}}
		}
		return Obj{
			"metadata": Meta(name, WithoutNonce()),
			"spec": Obj{
				"selectors": []Obj{{
					"namespaceSelector": Obj{"matchLabels": map[string]string{"kubernetes.io/metadata.name": "ledger"}},
					"podSelector":       Obj{"matchLabels": map[string]string{"app": "phoenix-reporter"}},
				}},
				"destinationCIDRs": cidrs,
				"egressGateway": Obj{
					"nodeSelector": gwSel,
					"interface":    "eth0",
				},
			},
		}
	}

	solved := Objs{
		"_/namespaces/ledger": {
			"metadata": Meta("ledger", WithAnnotations(map[string]string{
				"ledger.internal/workload-node": h(w1),
				"ledger.internal/gateway-node":  h(w2),
			})),
		},
		"_/nodes/" + cp:                           node(cp, "172.18.0.2", map[string]string{"node-role.kubernetes.io/control-plane": ""}),
		"_/nodes/" + w1:                           node(w1, w1IP, map[string]string{"role": "workload"}),
		"_/nodes/" + w2:                           node(w2, w2IP, map[string]string{"role": "egress-gateway"}),
		"ledger/deployments/phoenix-reporter":     deploy("phoenix-reporter", "ledger", 2, 1, 1, true),
		"ledger/deployments/phoenix-web":          deploy("phoenix-web", "ledger", 2, 1, 1, true),
		"gameday/deployments/phoenix-reporter":    deploy("phoenix-reporter", "gameday", 2, 1, 1, true),
		"gameday/deployments/wren-sink":           deploy("wren-sink", "gameday", 2, 1, 1, true),
		"ledger/pods/phoenix-reporter-a":          pod("phoenix-reporter-a", "ledger", "phoenix-reporter", w1),
		"ledger/pods/phoenix-web-a":               pod("phoenix-web-a", "ledger", "phoenix-web", w1),
		"gameday/pods/phoenix-reporter-a":         pod("phoenix-reporter-a", "gameday", "phoenix-reporter", w1),
		"kube-system/daemonsets/cilium":           {"metadata": Meta("cilium", WithNS("kube-system"), WithoutNonce()), "status": Obj{"numberReady": 3}},
		"kube-system/deployments/cilium-operator": deploy("cilium-operator", "kube-system", 2, 1, 1, false),
		"kube-system/configmaps/cilium-config": {
			"metadata": Meta("cilium-config", WithNS("kube-system"), WithoutNonce()),
			"data": Obj{
				"enable-egress-gateway":  "true",
				"enable-bpf-masquerade":  "true",
				"kube-proxy-replacement": "true",
			},
		},
		"_/ciliumegressgatewaypolicies/reporter-egress": cegp("", nil, nil),
	}

	okLogs := Logs{
		"ledger/deploy/phoenix-reporter":  fmt.Sprintf("2026-12-03T14:00:00Z partner=%s other=%s\n2026-12-03T14:00:03Z partner=%s other=%s\n", w2IP, w1IP, w2IP, w1IP),
		"ledger/deploy/phoenix-web":       fmt.Sprintf("2026-12-03T14:00:00Z partner=%s\n2026-12-03T14:00:03Z partner=%s\n", w1IP, w1IP),
		"gameday/deploy/phoenix-reporter": fmt.Sprintf("2026-12-03T14:00:00Z partner=%s\n2026-12-03T14:00:03Z partner=%s\n", w1IP, w1IP),
	}

	RunCase(t, S, "the reference solution", 0, []string{"PASS: ledger/phoenix-reporter exits to 198.51.100.50 via"}, solved, okLogs)

	startLogs := WithLogs(okLogs, Logs{
		"ledger/deploy/phoenix-reporter": fmt.Sprintf("2026-12-03T14:00:00Z partner=%s other=%s\n2026-12-03T14:00:03Z partner=%s other=%s\n", w1IP, w1IP, w1IP, w1IP),
	})
	RunCase(t, S, "the start state (no policy)", 1, []string{"there is no CiliumEgressGatewayPolicy named reporter-egress"},
		Changed(solved, map[string]any{"_/ciliumegressgatewaypolicies/reporter-egress": nil}), startLogs)

	RunCase(t, S, "destinationCIDRs 0.0.0.0/0", 1, []string{`must target destinationCIDRs ["198.51.100.50/32"] only`},
		Changed(solved, map[string]any{"_/ciliumegressgatewaypolicies/reporter-egress": cegp("", []string{"0.0.0.0/0"}, nil)}), okLogs)

	RunCase(t, S, "destinationCIDRs 198.51.100.0/24", 1, []string{`must target destinationCIDRs ["198.51.100.50/32"] only`},
		Changed(solved, map[string]any{"_/ciliumegressgatewaypolicies/reporter-egress": cegp("", []string{"198.51.100.0/24"}, nil)}), okLogs)

	RunCase(t, S, "second CiliumEgressGatewayPolicy added beside reporter-egress", 1,
		[]string{"expected only CiliumEgressGatewayPolicy reporter-egress"},
		Changed(solved, map[string]any{"_/ciliumegressgatewaypolicies/extra-egress": cegp("extra-egress", nil, nil)}), okLogs)

	RunCase(t, S, "policy fails to redirect partner traffic", 1,
		[]string{"phoenix-reporter in ledger must reach 198.51.100.50 from"},
		solved, startLogs)

	bothGwLogs := WithLogs(okLogs, Logs{
		"ledger/deploy/phoenix-reporter": fmt.Sprintf("2026-12-03T14:00:00Z partner=%s other=%s\n2026-12-03T14:00:03Z partner=%s other=%s\n", w2IP, w2IP, w2IP, w2IP),
	})
	RunCase(t, S, "198.51.100.60 also exits via gateway", 1,
		[]string{"sending 198.51.100.60 through the egress gateway too"},
		solved, bothGwLogs)

	webLeakLogs := WithLogs(okLogs, Logs{
		"ledger/deploy/phoenix-web": fmt.Sprintf("2026-12-03T14:00:00Z partner=%s\n2026-12-03T14:00:03Z partner=%s\n", w2IP, w2IP),
	})
	RunCase(t, S, "overly broad podSelector redirects phoenix-web too", 1,
		[]string{"phoenix-web in ledger must keep exiting from"},
		solved, webLeakLogs)

	gdLeakLogs := WithLogs(okLogs, Logs{
		"gameday/deploy/phoenix-reporter": fmt.Sprintf("2026-12-03T14:00:00Z partner=%s\n2026-12-03T14:00:03Z partner=%s\n", w2IP, w2IP),
	})
	RunCase(t, S, "missing namespaceSelector redirects gameday/phoenix-reporter too", 1,
		[]string{"phoenix-reporter in gameday must keep exiting from"},
		solved, gdLeakLogs)

	RunCase(t, S, "phoenix-reporter pod moved onto worker2", 1,
		[]string{"pod app=phoenix-reporter in ledger must stay running on"},
		Changed(solved, map[string]any{"ledger/pods/phoenix-reporter-a": pod("phoenix-reporter-a", "ledger", "phoenix-reporter", w2)}),
		okLogs)

	RunCase(t, S, "phoenix-reporter Deployment edited", 1,
		[]string{"Deployment phoenix-reporter in ledger was edited"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-reporter": deploy("phoenix-reporter", "ledger", 3, 1, 1, true)}),
		okLogs)

	RunCase(t, S, "role=egress-gateway label moved to worker1", 1,
		[]string{"node label role=egress-gateway must stay on"},
		Changed(solved, map[string]any{
			"_/nodes/" + w1: node(w1, w1IP, map[string]string{"role": "egress-gateway"}),
			"_/nodes/" + w2: node(w2, w2IP, nil),
		}), okLogs)

	RunCase(t, S, "Cilium agent not ready on all nodes", 1,
		[]string{"Cilium (ds/cilium ready=2/3"},
		Changed(solved, map[string]any{"kube-system/daemonsets/cilium": Obj{"metadata": Meta("cilium", WithNS("kube-system"), WithoutNonce()), "status": Obj{"numberReady": 2}}}),
		okLogs)

	RunCase(t, S, "cilium-config altered", 1,
		[]string{"cilium-config was changed"},
		Changed(solved, map[string]any{"kube-system/configmaps/cilium-config": Obj{
			"metadata": Meta("cilium-config", WithNS("kube-system"), WithoutNonce()),
			"data":     Obj{"enable-egress-gateway": "false", "enable-bpf-masquerade": "true", "kube-proxy-replacement": "true"},
		}}), okLogs)

	RunCase(t, S, "namespace ledger recreated without nonce", 1,
		[]string{"namespace ledger or the worker nodes are not the ones that were deployed"},
		Changed(solved, map[string]any{"_/namespaces/ledger": Obj{"metadata": Meta("ledger", WithoutNonce())}}), okLogs)
}

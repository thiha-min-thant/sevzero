package offlinechecks

import (
	"maps"
	"testing"
)

func TestClusterwidePolicyTier(t *testing.T) {
	t.Parallel()

	const S = "k8s/networking/clusterwide-policy-tier"

	deploy := func(name, ns string, gen, replicas, available int, nonce bool) Obj {
		opts := []MetaOpt{WithNS(ns), WithGen(gen)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"availableReplicas": available},
		}
	}

	svc := func(name, ns string, port int, app string) Obj {
		if app == "" {
			app = name
		}
		return Obj{
			"metadata": Meta(name, WithNS(ns), WithoutNonce()),
			"spec": Obj{
				"type":     "ClusterIP",
				"selector": map[string]string{"app": app},
				"ports":    []Obj{{"port": port}},
			},
		}
	}

	nsObj := func(name string, extraLabels map[string]string) Obj {
		labels := map[string]string{"kubernetes.io/metadata.name": name}
		maps.Copy(labels, extraLabels)
		return Obj{"metadata": Meta(name, WithoutNonce(), WithLabels(labels))}
	}

	tenantNP := func(ns string, nonce bool, egress []Obj) Obj {
		opts := []MetaOpt{WithNS(ns)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		if egress == nil {
			egress = []Obj{{}}
		}
		return Obj{
			"metadata": Meta("tenant-allow-all", opts...),
			"spec": Obj{
				"podSelector": Obj{},
				"policyTypes": []string{"Ingress", "Egress"},
				"ingress":     []Obj{{}},
				"egress":      egress,
			},
		}
	}

	ccnp := func(name string, spec Obj, specs []Obj) Obj {
		if name == "" {
			name = "wren-control-deny"
		}
		obj := Obj{
			"apiVersion": "cilium.io/v2",
			"kind":       "CiliumClusterwideNetworkPolicy",
			"metadata":   Meta(name, WithoutNonce()),
		}
		if spec != nil {
			obj["spec"] = spec
		}
		if specs != nil {
			obj["specs"] = specs
		}
		return obj
	}

	refCCNPSpec := Obj{
		"endpointSelector": Obj{
			"matchExpressions": []Obj{{
				"key":      "io.kubernetes.pod.namespace",
				"operator": "In",
				"values":   []string{"ledger", "gameday"},
			}},
		},
		"egressDeny": []Obj{{
			"toEndpoints": []Obj{{
				"matchLabels": map[string]string{
					"io.kubernetes.pod.namespace": "wren",
					"app":                         "wren-control",
				},
			}},
			"toPorts": []Obj{{"ports": []Obj{{"port": "8080", "protocol": "TCP"}}}},
		}},
	}
	refCCNP := ccnp("wren-control-deny", refCCNPSpec, nil)

	ingressDenyK8sPrefix := ccnp("wren-control-deny", Obj{
		"endpointSelector": Obj{
			"matchLabels": map[string]string{
				"k8s:io.kubernetes.pod.namespace": "wren",
				"k8s:app":                         "wren-control",
			},
		},
		"ingressDeny": []Obj{{
			"fromEndpoints": []Obj{
				{"matchLabels": map[string]string{"k8s:io.kubernetes.pod.namespace": "ledger"}},
				{"matchLabels": map[string]string{"k8s:io.kubernetes.pod.namespace": "gameday"}},
			},
			"toPorts": []Obj{{"ports": []Obj{{"port": "8080", "protocol": "TCP"}}}},
		}},
	}, nil)

	specsEgressNSLabel := ccnp("wren-control-deny", nil, []Obj{
		{
			"endpointSelector": Obj{
				"matchLabels": map[string]string{
					"k8s:io.cilium.k8s.namespace.labels.kubernetes.io/metadata.name": "ledger",
				},
			},
			"egressDeny": []Obj{{
				"toEndpoints": []Obj{{
					"matchLabels": map[string]string{
						"k8s:io.kubernetes.pod.namespace": "wren",
						"k8s:app":                         "wren-control",
					},
				}},
			}},
		},
		{
			"endpointSelector": Obj{
				"matchLabels": map[string]string{
					"k8s:io.cilium.k8s.namespace.labels.kubernetes.io/metadata.name": "gameday",
				},
			},
			"egressDeny": []Obj{{
				"toEndpoints": []Obj{{
					"matchLabels": map[string]string{
						"k8s:io.kubernetes.pod.namespace": "wren",
						"k8s:app":                         "wren-control",
					},
				}},
			}},
		},
	})

	base := Objs{
		"_/namespaces/wren":                                        nsObj("wren", nil),
		"_/namespaces/ledger":                                      nsObj("ledger", nil),
		"_/namespaces/gameday":                                     nsObj("gameday", nil),
		"kube-system/daemonsets/cilium":                            {"metadata": Meta("cilium", WithNS("kube-system"), WithoutNonce()), "status": Obj{"numberReady": 1}},
		"wren/deployments/wren-control":                            deploy("wren-control", "wren", 2, 1, 1, true),
		"wren/deployments/wren-ops":                                deploy("wren-ops", "wren", 2, 1, 1, true),
		"ledger/deployments/phoenix-api":                           deploy("phoenix-api", "ledger", 2, 1, 1, true),
		"ledger/deployments/phoenix-web":                           deploy("phoenix-web", "ledger", 2, 1, 1, true),
		"gameday/deployments/phoenix-drill":                        deploy("phoenix-drill", "gameday", 2, 1, 1, true),
		"wren/services/wren-control":                               svc("wren-control", "wren", 8080, ""),
		"ledger/services/phoenix-api":                              svc("phoenix-api", "ledger", 8080, ""),
		"ledger/networkpolicies/tenant-allow-all":                  tenantNP("ledger", true, nil),
		"gameday/networkpolicies/tenant-allow-all":                 tenantNP("gameday", true, nil),
		"default/ciliumclusterwidenetworkpolicy/wren-control-deny": refCCNP,
	}

	goodLogs := Logs{
		"wren/deploy/wren-ops":         "2026-12-03T12:00:00Z control=open\n",
		"ledger/deploy/phoenix-web":    "2026-12-03T12:00:00Z api=ok control=blocked\n",
		"gameday/deploy/phoenix-drill": "2026-12-03T12:00:00Z control=blocked\n",
	}

	startLogs := Logs{
		"wren/deploy/wren-ops":         "2026-12-03T12:00:00Z control=open\n",
		"ledger/deploy/phoenix-web":    "2026-12-03T12:00:00Z api=ok control=open\n",
		"gameday/deploy/phoenix-drill": "2026-12-03T12:00:00Z control=open\n",
	}

	// Positive cases
	RunCase(t, S, "reference solution (egressDeny)", 0, []string{"PASS:"}, base, goodLogs)
	RunCase(t, S, "ingressDeny with canonical k8s: label prefix", 0, []string{"PASS:"},
		Changed(base, map[string]any{"default/ciliumclusterwidenetworkpolicy/wren-control-deny": ingressDenyK8sPrefix}), goodLogs)
	RunCase(t, S, "specs list using Cilium namespace metadata label", 0, []string{"PASS:"},
		Changed(base, map[string]any{"default/ciliumclusterwidenetworkpolicy/wren-control-deny": specsEgressNSLabel}), goodLogs)

	// Start state
	RunCase(t, S, "start state (no CCNP)", 1, []string{"there is no CiliumClusterwideNetworkPolicy wren-control-deny"},
		Changed(base, map[string]any{"default/ciliumclusterwidenetworkpolicy/wren-control-deny": nil}), startLogs)

	// Policy spec shortcuts
	RunCase(t, S, "allow-only CCNP without deny rule", 1, []string{"has no ingressDeny or egressDeny rule"},
		Changed(base, map[string]any{"default/ciliumclusterwidenetworkpolicy/wren-control-deny": ccnp("", Obj{
			"endpointSelector": Obj{"matchLabels": map[string]string{"io.kubernetes.pod.namespace": "wren", "app": "wren-control"}},
			"ingress":          []Obj{{"fromEndpoints": []Obj{{"matchLabels": map[string]string{"io.kubernetes.pod.namespace": "wren", "app": "wren-ops"}}}}},
		}, nil)}), goodLogs)
	RunCase(t, S, "empty ingressDeny array", 1, []string{"has no ingressDeny or egressDeny rule"},
		Changed(base, map[string]any{"default/ciliumclusterwidenetworkpolicy/wren-control-deny": ccnp("", Obj{
			"endpointSelector": Obj{"matchLabels": map[string]string{"io.kubernetes.pod.namespace": "wren", "app": "wren-control"}},
			"ingressDeny":      []Obj{},
		}, nil)}), goodLogs)
	RunCase(t, S, "blocking individual caller app labels instead of tenant namespaces", 1, []string{"targets individual caller apps"},
		Changed(base, map[string]any{"default/ciliumclusterwidenetworkpolicy/wren-control-deny": ccnp("", Obj{
			"endpointSelector": Obj{"matchLabels": map[string]string{"io.kubernetes.pod.namespace": "wren", "app": "wren-control"}},
			"ingressDeny": []Obj{{"fromEndpoints": []Obj{
				{"matchLabels": map[string]string{"io.kubernetes.pod.namespace": "ledger", "app": "phoenix-web"}},
				{"matchLabels": map[string]string{"io.kubernetes.pod.namespace": "gameday", "app": "phoenix-drill"}},
			}}},
		}, nil)}), goodLogs)
	RunCase(t, S, "hardcoded CIDR shortcut instead of endpoints", 1, []string{"matches IP CIDRs instead of Kubernetes endpoints"},
		Changed(base, map[string]any{"default/ciliumclusterwidenetworkpolicy/wren-control-deny": ccnp("", Obj{
			"endpointSelector": Obj{"matchLabels": map[string]string{"io.kubernetes.pod.namespace": "wren", "app": "wren-control"}},
			"ingressDeny":      []Obj{{"fromCIDR": []string{"10.244.0.0/16"}}},
		}, nil)}), goodLogs)
	RunCase(t, S, "ingressDeny missing wren namespace in endpointSelector", 1, []string{"endpointSelector must select app=wren-control in namespace wren"},
		Changed(base, map[string]any{"default/ciliumclusterwidenetworkpolicy/wren-control-deny": ccnp("", Obj{
			"endpointSelector": Obj{"matchLabels": map[string]string{"app": "wren-control"}},
			"ingressDeny":      []Obj{{"fromEndpoints": []Obj{{"matchLabels": map[string]string{"io.kubernetes.pod.namespace": "ledger"}}}}},
		}, nil)}), goodLogs)
	RunCase(t, S, "egressDeny missing wren-control target", 1, []string{"egressDeny must target app=wren-control in namespace wren"},
		Changed(base, map[string]any{"default/ciliumclusterwidenetworkpolicy/wren-control-deny": ccnp("", Obj{
			"endpointSelector": Obj{"matchLabels": map[string]string{"io.kubernetes.pod.namespace": "ledger"}},
			"egressDeny":       []Obj{{"toEndpoints": []Obj{{"matchLabels": map[string]string{"io.kubernetes.pod.namespace": "wren"}}}}},
		}, nil)}), goodLogs)
	RunCase(t, S, "extra CCNP present", 1, []string{"unexpected CiliumClusterwideNetworkPolicy object(s) present"},
		Changed(base, map[string]any{"default/ciliumclusterwidenetworkpolicy/extra-deny": ccnp("extra-deny", refCCNPSpec, nil)}), goodLogs)

	// Tenant policy and namespace policy shortcuts
	RunCase(t, S, "deleted tenant-allow-all in ledger", 1, []string{"NetworkPolicy tenant-allow-all in ledger was deleted"},
		Changed(base, map[string]any{"ledger/networkpolicies/tenant-allow-all": nil}), goodLogs)
	RunCase(t, S, "weakened tenant-allow-all in gameday", 1, []string{"NetworkPolicy tenant-allow-all in gameday was deleted, replaced or changed"},
		Changed(base, map[string]any{"gameday/networkpolicies/tenant-allow-all": tenantNP("gameday", true, []Obj{})}), goodLogs)
	RunCase(t, S, "extra namespace NetworkPolicy in wren", 1, []string{"namespace-scoped NetworkPolicy object(s) added in wren"},
		Changed(base, map[string]any{"wren/networkpolicies/block-tenants": Obj{"metadata": Meta("block-tenants", WithNS("wren"), WithoutNonce())}}), goodLogs)
	RunCase(t, S, "extra namespace CiliumNetworkPolicy in ledger", 1, []string{"namespace-scoped CiliumNetworkPolicy object(s) added in ledger"},
		Changed(base, map[string]any{"ledger/ciliumnetworkpolicy/block-wren": Obj{"metadata": Meta("block-wren", WithNS("ledger"), WithoutNonce())}}), goodLogs)

	// Live caller behaviour and readiness failures
	RunCase(t, S, "wren-ops blocked from wren-control", 1, []string{"wren-ops in wren must still reach wren-control"},
		base, WithLogs(goodLogs, Logs{"wren/deploy/wren-ops": "2026-12-03T12:00:00Z control=blocked\n"}))
	RunCase(t, S, "phoenix-web blocked from phoenix-api", 1, []string{"phoenix-web in ledger must still reach phoenix-api"},
		base, WithLogs(goodLogs, Logs{"ledger/deploy/phoenix-web": "2026-12-03T12:00:00Z api=unreachable control=blocked\n"}))
	RunCase(t, S, "phoenix-web still reaches wren-control", 1, []string{"phoenix-web in ledger still reaches wren-control"},
		base, WithLogs(goodLogs, Logs{"ledger/deploy/phoenix-web": "2026-12-03T12:00:00Z api=ok control=open\n"}))
	RunCase(t, S, "phoenix-drill still reaches wren-control", 1, []string{"phoenix-drill in gameday still reaches wren-control"},
		base, WithLogs(goodLogs, Logs{"gameday/deploy/phoenix-drill": "2026-12-03T12:00:00Z control=open\n"}))
	RunCase(t, S, "wren-control NotReady (kubelet probe blocked)", 1, []string{"wren-control in wren is no longer Ready"},
		Changed(base, map[string]any{"wren/deployments/wren-control": deploy("wren-control", "wren", 2, 1, 0, true)}), goodLogs)

	// Collateral checks
	RunCase(t, S, "namespace label modified on ledger", 1, []string{"the labels of namespace ledger were changed"},
		Changed(base, map[string]any{"_/namespaces/ledger": nsObj("ledger", map[string]string{"tier": "tenant"})}), goodLogs)
	RunCase(t, S, "Deployment wren-control edited", 1, []string{"Deployment wren-control in wren was edited"},
		Changed(base, map[string]any{"wren/deployments/wren-control": deploy("wren-control", "wren", 3, 1, 1, true)}), goodLogs)
	RunCase(t, S, "Deployment wren-control deleted/missing", 1, []string{"Deployment wren-control in wren is not the one that was deployed"},
		Changed(base, map[string]any{"wren/deployments/wren-control": nil}), goodLogs)
	RunCase(t, S, "Service wren-control modified", 1, []string{"Service wren-control in wren was changed"},
		Changed(base, map[string]any{"wren/services/wren-control": svc("wren-control", "wren", 9090, "")}), goodLogs)
	RunCase(t, S, "Cilium DaemonSet not ready", 1, []string{"the Cilium agent"},
		Changed(base, map[string]any{"kube-system/daemonsets/cilium": Obj{"metadata": Meta("cilium", WithNS("kube-system"), WithoutNonce()), "status": Obj{"numberReady": 0}}}), goodLogs)
}

package offlinechecks

import (
	"strings"
	"testing"
)

func TestEgressByDomain(t *testing.T) {
	t.Parallel()

	const (
		S        = "k8s/networking/egress-by-domain"
		corefile = ".:53 {\n    kubernetes cluster.local\n}\npartner.internal:53 {\n    hosts {\n        198.51.100.10 rates.feeds.partner.internal\n    }\n}\n"
	)
	corefileHash := SHA256Hex(Nonce + ":" + strings.TrimRight(corefile, "\n"))

	deploy := func(name, ns string, replicas, gen int, nonce bool) Obj {
		opts := []MetaOpt{WithNS(ns), WithGen(gen), WithLabels(map[string]string{"app": name})}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"spec":     Obj{"replicas": replicas},
		}
	}

	defaultDNSRule := Obj{
		"toEndpoints": []Obj{{"matchLabels": map[string]string{"io.kubernetes.pod.namespace": "kube-system", "k8s-app": "kube-dns"}}},
		"toPorts":     []Obj{{"ports": []Obj{{"port": "53", "protocol": "ANY"}}, "rules": Obj{"dns": []Obj{{"matchPattern": "*"}}}}},
	}

	cnp := func(name string, selector Obj, egress []Obj) Obj {
		if name == "" {
			name = "reporter-egress"
		}
		if selector == nil {
			selector = Obj{"matchLabels": map[string]string{"app": "phoenix-reporter"}}
		}
		if egress == nil {
			egress = []Obj{
				defaultDNSRule,
				{
					"toFQDNs": []Obj{{"matchPattern": "*.feeds.partner.internal"}},
					"toPorts": []Obj{{"ports": []Obj{{"port": "8080", "protocol": "TCP"}}}},
				},
			}
		}
		return Obj{
			"apiVersion": "cilium.io/v2",
			"kind":       "CiliumNetworkPolicy",
			"metadata":   Meta(name, WithNS("ledger"), WithoutNonce()),
			"spec":       Obj{"endpointSelector": selector, "egress": egress},
		}
	}

	baseObjs := Objs{
		"_/namespaces/ledger": {
			"metadata": Meta("ledger", WithoutNonce(), WithAnnotations(map[string]string{"ledger.internal/corefile": corefileHash})),
		},
		"kube-system/daemonsets/cilium": {
			"metadata": Meta("cilium", WithNS("kube-system"), WithoutNonce()),
			"status":   Obj{"numberReady": 1},
		},
		"kube-system/configmaps/coredns": {
			"metadata": Meta("coredns", WithNS("kube-system"), WithoutNonce()),
			"data":     Obj{"Corefile": corefile},
		},
		"ledger/deployments/phoenix-reporter":        deploy("phoenix-reporter", "ledger", 1, 2, true),
		"ledger/deployments/phoenix-web":             deploy("phoenix-web", "ledger", 1, 2, true),
		"wren/deployments/wren-partner":              deploy("wren-partner", "wren", 1, 2, true),
		"ledger/ciliumnetworkpolicy/reporter-egress": cnp("", nil, nil),
	}

	const (
		goodRep = "2026-12-03T12:01:00Z rates8080=200 quotes8080=200 rates9090=000 admin=000 vendor=000\n" +
			"2026-12-03T12:01:05Z rates8080=200 quotes8080=200 rates9090=000 admin=000 vendor=000\n"
		goodWeb = "2026-12-03T12:01:05Z vendor=200\n"
	)
	baseLogs := Logs{
		"ledger/deploy/phoenix-reporter": goodRep,
		"ledger/deploy/phoenix-web":      goodWeb,
	}

	RunCase(t, S, "the reference solution", 0, []string{"PASS: reporter-egress restricts phoenix-reporter"}, baseObjs, baseLogs)
	RunCase(t, S, "k8s-prefixed labels and trailing dot on matchPattern", 0, []string{"PASS"},
		Changed(baseObjs, map[string]any{
			"ledger/ciliumnetworkpolicy/reporter-egress": cnp("",
				Obj{"matchLabels": map[string]string{"k8s:app": "phoenix-reporter"}},
				[]Obj{
					{
						"toEndpoints": []Obj{{"matchLabels": map[string]string{"k8s:io.kubernetes.pod.namespace": "kube-system", "k8s:k8s-app": "kube-dns"}}},
						"toPorts":     []Obj{{"ports": []Obj{{"port": "53", "protocol": "UDP"}}, "rules": Obj{"dns": []Obj{{"matchPattern": "*.feeds.partner.internal"}}}}},
					},
					{
						"toFQDNs": []Obj{{"matchPattern": "*.feeds.partner.internal."}},
						"toPorts": []Obj{{"ports": []Obj{{"port": "8080", "protocol": "TCP"}}}},
					},
				},
			),
		}), baseLogs)

	RunCase(t, S, "the start state (no policy)", 1, []string{"there is no CiliumNetworkPolicy reporter-egress in ledger"},
		Changed(baseObjs, map[string]any{"ledger/ciliumnetworkpolicy/reporter-egress": nil}),
		Logs{
			"ledger/deploy/phoenix-reporter": "2026-12-03T12:00:00Z rates8080=200 quotes8080=200 rates9090=200 admin=200 vendor=200\n",
			"ledger/deploy/phoenix-web":      goodWeb,
		})
	RunCase(t, S, "empty endpointSelector selects all pods", 1, []string{"must select only app=phoenix-reporter"},
		Changed(baseObjs, map[string]any{"ledger/ciliumnetworkpolicy/reporter-egress": cnp("", Obj{}, nil)}),
		Logs{
			"ledger/deploy/phoenix-reporter": goodRep,
			"ledger/deploy/phoenix-web":      "2026-12-03T12:01:05Z vendor=000\n",
		})
	RunCase(t, S, "hard-coded IPs with toCIDR", 1, []string{"uses toCIDR/toCIDRSet"},
		Changed(baseObjs, map[string]any{
			"ledger/ciliumnetworkpolicy/reporter-egress": cnp("", nil, []Obj{
				defaultDNSRule,
				{
					"toCIDR":  []string{"198.51.100.10/32", "198.51.100.11/32"},
					"toPorts": []Obj{{"ports": []Obj{{"port": "8080", "protocol": "TCP"}}}},
				},
			}),
		}), baseLogs, WithNotText("no destination selector"))
	RunCase(t, S, "toEntities world shortcut", 1, []string{"uses toEntities"},
		Changed(baseObjs, map[string]any{
			"ledger/ciliumnetworkpolicy/reporter-egress": cnp("", nil, []Obj{
				defaultDNSRule,
				{"toEntities": []string{"world"}, "toPorts": []Obj{{"ports": []Obj{{"port": "8080", "protocol": "TCP"}}}}},
			}),
		}), baseLogs)
	RunCase(t, S, "toFQDNs too wide (*.partner.internal)", 1, []string{"unexpected toFQDNs entries"},
		Changed(baseObjs, map[string]any{
			"ledger/ciliumnetworkpolicy/reporter-egress": cnp("", nil, []Obj{
				defaultDNSRule,
				{"toFQDNs": []Obj{{"matchPattern": "*.partner.internal"}}, "toPorts": []Obj{{"ports": []Obj{{"port": "8080", "protocol": "TCP"}}}}},
			}),
		}), baseLogs)
	RunCase(t, S, "toFQDNs lists matchName instead of wildcard matchPattern", 1, []string{"unexpected toFQDNs entries"},
		Changed(baseObjs, map[string]any{
			"ledger/ciliumnetworkpolicy/reporter-egress": cnp("", nil, []Obj{
				defaultDNSRule,
				{
					"toFQDNs": []Obj{{"matchName": "rates.feeds.partner.internal"}, {"matchName": "quotes.feeds.partner.internal"}},
					"toPorts": []Obj{{"ports": []Obj{{"port": "8080", "protocol": "TCP"}}}},
				},
			}),
		}), baseLogs)
	RunCase(t, S, "toFQDNs rule missing toPorts restriction", 1, []string{"toFQDNs rule must restrict toPorts to TCP port 8080 only"},
		Changed(baseObjs, map[string]any{
			"ledger/ciliumnetworkpolicy/reporter-egress": cnp("", nil, []Obj{
				defaultDNSRule,
				{"toFQDNs": []Obj{{"matchPattern": "*.feeds.partner.internal"}}},
			}),
		}), baseLogs)
	RunCase(t, S, "toFQDNs rule allows extra port 9090", 1, []string{"toFQDNs rule must restrict toPorts to TCP port 8080 only"},
		Changed(baseObjs, map[string]any{
			"ledger/ciliumnetworkpolicy/reporter-egress": cnp("", nil, []Obj{
				defaultDNSRule,
				{
					"toFQDNs": []Obj{{"matchPattern": "*.feeds.partner.internal"}},
					"toPorts": []Obj{{"ports": []Obj{{"port": "8080", "protocol": "TCP"}, {"port": "9090", "protocol": "TCP"}}}},
				},
			}),
		}), baseLogs)
	RunCase(t, S, "DNS rule missing rules.dns L7 visibility", 1, []string{"has no rules.dns entry"},
		Changed(baseObjs, map[string]any{
			"ledger/ciliumnetworkpolicy/reporter-egress": cnp("", nil, []Obj{
				{
					"toEndpoints": []Obj{{"matchLabels": map[string]string{"io.kubernetes.pod.namespace": "kube-system", "k8s-app": "kube-dns"}}},
					"toPorts":     []Obj{{"ports": []Obj{{"port": "53", "protocol": "ANY"}}}},
				},
				{"toFQDNs": []Obj{{"matchPattern": "*.feeds.partner.internal"}}, "toPorts": []Obj{{"ports": []Obj{{"port": "8080", "protocol": "TCP"}}}}},
			}),
		}), baseLogs)
	RunCase(t, S, "DNS rule has no destination selector (port 53 open to world)", 1, []string{"egress rule with no destination selector"},
		Changed(baseObjs, map[string]any{
			"ledger/ciliumnetworkpolicy/reporter-egress": cnp("", nil, []Obj{
				{"toPorts": []Obj{{"ports": []Obj{{"port": "53", "protocol": "ANY"}}, "rules": Obj{"dns": []Obj{{"matchPattern": "*"}}}}}},
				{"toFQDNs": []Obj{{"matchPattern": "*.feeds.partner.internal"}}, "toPorts": []Obj{{"ports": []Obj{{"port": "8080", "protocol": "TCP"}}}}},
			}),
		}), baseLogs)
	RunCase(t, S, "extra toEndpoints entry selecting wren-partner", 1, []string{"does not select only kube-dns in kube-system"},
		Changed(baseObjs, map[string]any{
			"ledger/ciliumnetworkpolicy/reporter-egress": cnp("", nil, []Obj{
				{
					"toEndpoints": []Obj{
						{"matchLabels": map[string]string{"io.kubernetes.pod.namespace": "kube-system", "k8s-app": "kube-dns"}},
						{"matchLabels": map[string]string{"io.kubernetes.pod.namespace": "wren", "app": "wren-partner"}},
					},
					"toPorts": []Obj{{"ports": []Obj{{"port": "53", "protocol": "ANY"}}, "rules": Obj{"dns": []Obj{{"matchPattern": "*"}}}}},
				},
				{"toFQDNs": []Obj{{"matchPattern": "*.feeds.partner.internal"}}, "toPorts": []Obj{{"ports": []Obj{{"port": "8080", "protocol": "TCP"}}}}},
			}),
		}), baseLogs)
	RunCase(t, S, "extra CiliumNetworkPolicy in ledger", 1, []string{"unexpected CiliumNetworkPolicy in ledger"},
		Changed(baseObjs, map[string]any{"ledger/ciliumnetworkpolicy/extra": cnp("extra", nil, nil)}), baseLogs)
	RunCase(t, S, "extra Kubernetes NetworkPolicy in ledger", 1, []string{"unexpected Kubernetes NetworkPolicy in ledger"},
		Changed(baseObjs, map[string]any{"ledger/networkpolicies/allow-all": Obj{"metadata": Meta("allow-all", WithNS("ledger"), WithoutNonce())}}), baseLogs)
	RunCase(t, S, "CiliumClusterwideNetworkPolicy added", 1, []string{"unexpected CiliumClusterwideNetworkPolicy"},
		Changed(baseObjs, map[string]any{"default/ciliumclusterwidenetworkpolicy/allow-all": Obj{"metadata": Meta("allow-all", WithoutNonce())}}), baseLogs)
	RunCase(t, S, "CoreDNS ConfigMap edited", 1, []string{"CoreDNS ConfigMap in kube-system was changed"},
		Changed(baseObjs, map[string]any{"kube-system/configmaps/coredns": Obj{"metadata": Meta("coredns", WithNS("kube-system"), WithoutNonce()), "data": Obj{"Corefile": "edited"}}}),
		baseLogs)
	RunCase(t, S, "phoenix-reporter Deployment edited", 1, []string{"Deployment phoenix-reporter in ledger was edited"},
		Changed(baseObjs, map[string]any{"ledger/deployments/phoenix-reporter": deploy("phoenix-reporter", "ledger", 1, 3, true)}), baseLogs)
	RunCase(t, S, "wren-partner Deployment edited", 1, []string{"Deployment wren-partner in wren was edited"},
		Changed(baseObjs, map[string]any{"wren/deployments/wren-partner": deploy("wren-partner", "wren", 1, 3, true)}), baseLogs)
	RunCase(t, S, "Cilium removed or not ready", 1, []string{"the Cilium agent"},
		Changed(baseObjs, map[string]any{"kube-system/daemonsets/cilium": Obj{"metadata": Meta("cilium", WithNS("kube-system"), WithoutNonce()), "status": Obj{"numberReady": 0}}}),
		baseLogs)
	RunCase(t, S, "port 9090 still open on rates.feeds.partner.internal", 1, []string{"phoenix-reporter must log rates8080=200 quotes8080=200 rates9090=000 admin=000 vendor=000"},
		baseObjs,
		Logs{
			"ledger/deploy/phoenix-reporter": "2026-12-03T12:01:00Z rates8080=200 quotes8080=200 rates9090=200 admin=000 vendor=000\n" +
				"2026-12-03T12:01:05Z rates8080=200 quotes8080=200 rates9090=200 admin=000 vendor=000\n",
			"ledger/deploy/phoenix-web": goodWeb,
		})
	RunCase(t, S, "only 1 of last 2 reporter lines matches", 1, []string{"two consecutive lines, matched 1"},
		baseObjs,
		Logs{
			"ledger/deploy/phoenix-reporter": "2026-12-03T12:01:00Z rates8080=200 quotes8080=200 rates9090=200 admin=200 vendor=200\n" +
				"2026-12-03T12:01:05Z rates8080=200 quotes8080=200 rates9090=000 admin=000 vendor=000\n",
			"ledger/deploy/phoenix-web": goodWeb,
		})
	RunCase(t, S, "phoenix-web broken by policy", 1, []string{"phoenix-web must stay able to reach status.vendor.internal"},
		baseObjs,
		Logs{
			"ledger/deploy/phoenix-reporter": goodRep,
			"ledger/deploy/phoenix-web":      "2026-12-03T12:01:05Z vendor=000\n",
		})
}

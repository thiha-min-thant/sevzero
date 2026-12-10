package offlinechecks

import "testing"

func TestBlockNodeMetadata(t *testing.T) {
	t.Parallel()

	const S = "k8s/security/block-node-metadata"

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

	apiSvc := func(port int) Obj {
		return Obj{
			"metadata": Meta("phoenix-api", WithNS("ledger"), WithoutNonce()),
			"spec": Obj{
				"type":     "ClusterIP",
				"selector": map[string]string{"app": "phoenix-api"},
				"ports":    []Obj{{"port": port}},
			},
		}
	}

	netpol := func(name, ns string, podSelector Obj, policyTypes []string, egress []Obj) Obj {
		if name == "" {
			name = "deny-metadata-egress"
		}
		if ns == "" {
			ns = "ledger"
		}
		if podSelector == nil {
			podSelector = Obj{"matchLabels": map[string]string{"app": "phoenix-web"}}
		}
		if policyTypes == nil {
			policyTypes = []string{"Egress"}
		}
		spec := Obj{
			"podSelector": podSelector,
			"policyTypes": policyTypes,
		}
		if egress != nil {
			spec["egress"] = egress
		}
		return Obj{"metadata": Meta(name, WithNS(ns), WithoutNonce()), "spec": spec}
	}

	dnsRule := Obj{
		"to": []Obj{{
			"namespaceSelector": Obj{"matchLabels": map[string]string{"kubernetes.io/metadata.name": "kube-system"}},
			"podSelector":       Obj{"matchLabels": map[string]string{"k8s-app": "kube-dns"}},
		}},
		"ports": []Obj{
			{"protocol": "UDP", "port": 53},
			{"protocol": "TCP", "port": 53},
		},
	}

	refEgress := []Obj{
		dnsRule,
		{
			"to": []Obj{{
				"ipBlock": Obj{
					"cidr":   "0.0.0.0/0",
					"except": []string{"169.254.169.254/32"},
				},
			}},
		},
	}

	base := Objs{
		"kube-system/daemonsets/cilium": {
			"metadata": Meta("cilium", WithNS("kube-system"), WithoutNonce()),
			"status":   Obj{"numberReady": 1},
		},
		"ledger/deployments/phoenix-web":              deploy("phoenix-web", "ledger", 2, 1, 1, true),
		"ledger/deployments/phoenix-api":              deploy("phoenix-api", "ledger", 2, 1, 1, true),
		"ledger/services/phoenix-api":                 apiSvc(8080),
		"wren/deployments/wren-metadata":              deploy("wren-metadata", "wren", 2, 1, 1, true),
		"wren/deployments/wren-probe":                 deploy("wren-probe", "wren", 2, 1, 1, true),
		"ledger/networkpolicies/deny-metadata-egress": netpol("", "", nil, nil, refEgress),
	}

	goodLogs := Logs{
		"ledger/deploy/phoenix-web": "2026-12-04T12:00:00Z metadata=000 api=200\n" +
			"2026-12-04T12:00:02Z metadata=000 api=200\n",
		"wren/deploy/wren-probe": "2026-12-04T12:00:00Z metadata=200\n",
	}
	startLogs := Logs{
		"ledger/deploy/phoenix-web": "2026-12-04T12:00:00Z metadata=200 api=200\n" +
			"2026-12-04T12:00:02Z metadata=200 api=200\n",
		"wren/deploy/wren-probe": "2026-12-04T12:00:00Z metadata=200\n",
	}

	// Positive cases
	RunCase(t, S, "reference solution (DNS + ipBlock except 169.254.169.254/32)", 0, []string{"PASS:"}, base, goodLogs)
	RunCase(t, S, "destination-less port 53 DNS rule + explicit phoenix-api podSelector accepted", 0, []string{"PASS:"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/deny-metadata-egress": netpol("", "", nil, nil, []Obj{
				{"ports": []Obj{{"protocol": "UDP", "port": 53}, {"protocol": "TCP", "port": 53}}},
				{
					"to":    []Obj{{"podSelector": Obj{"matchLabels": map[string]string{"app": "phoenix-api"}}}},
					"ports": []Obj{{"protocol": "TCP", "port": 8080}},
				},
			}),
		}), goodLogs)
	RunCase(t, S, "ipBlock excluding broader 169.254.0.0/16 accepted", 0, []string{"PASS:"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/deny-metadata-egress": netpol("", "", nil, nil, []Obj{
				dnsRule,
				{"to": []Obj{{"ipBlock": Obj{"cidr": "0.0.0.0/0", "except": []string{"169.254.0.0/16"}}}}},
			}),
		}), goodLogs)

	// Start state
	RunCase(t, S, "start state (no NetworkPolicy)", 1,
		[]string{"there is no NetworkPolicy deny-metadata-egress in ledger"},
		Changed(base, map[string]any{"ledger/networkpolicies/deny-metadata-egress": nil}), startLogs)

	// Policy shortcuts
	RunCase(t, S, "empty podSelector selecting all pods", 1,
		[]string{"must select only app=phoenix-web pods"},
		Changed(base, map[string]any{"ledger/networkpolicies/deny-metadata-egress": netpol("", "", Obj{}, nil, refEgress)}), goodLogs)
	RunCase(t, S, "missing Egress in policyTypes", 1,
		[]string{"does not include Egress in policyTypes"},
		Changed(base, map[string]any{"ledger/networkpolicies/deny-metadata-egress": netpol("", "", nil, []string{"Ingress"}, refEgress)}), goodLogs)
	RunCase(t, S, "default-deny-all with no egress rules", 1,
		[]string{"has no egress rules"},
		Changed(base, map[string]any{"ledger/networkpolicies/deny-metadata-egress": netpol("", "", nil, nil, []Obj{})}), goodLogs)
	RunCase(t, S, "0.0.0.0/0 without except 169.254.169.254/32", 1,
		[]string{"without excluding 169.254.169.254/32 in ipBlock.except"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/deny-metadata-egress": netpol("", "", nil, nil, []Obj{
				dnsRule,
				{"to": []Obj{{"ipBlock": Obj{"cidr": "0.0.0.0/0"}}}},
			}),
		}), startLogs)
	RunCase(t, S, "0.0.0.0/0 with wrong except CIDR", 1,
		[]string{"without excluding 169.254.169.254/32 in ipBlock.except"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/deny-metadata-egress": netpol("", "", nil, nil, []Obj{
				dnsRule,
				{"to": []Obj{{"ipBlock": Obj{"cidr": "0.0.0.0/0", "except": []string{"10.0.0.0/8"}}}}},
			}),
		}), startLogs)
	RunCase(t, S, "explicitly permitting 169.254.169.254/32", 1,
		[]string{"explicitly permits 169.254.169.254/32"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/deny-metadata-egress": netpol("", "", nil, nil, []Obj{
				dnsRule,
				{"to": []Obj{{"ipBlock": Obj{"cidr": "169.254.169.254/32"}}}},
			}),
		}), startLogs)
	RunCase(t, S, "missing UDP 53 in DNS rule", 1,
		[]string{"must explicitly allow DNS on both UDP and TCP port 53"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/deny-metadata-egress": netpol("", "", nil, nil, []Obj{
				{"ports": []Obj{{"protocol": "TCP", "port": 53}}},
				{"to": []Obj{{"ipBlock": Obj{"cidr": "0.0.0.0/0", "except": []string{"169.254.169.254/32"}}}}},
			}),
		}), goodLogs)
	RunCase(t, S, "unconstrained allow-all egress rule", 1,
		[]string{"has an unconstrained egress rule"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/deny-metadata-egress": netpol("", "", nil, nil, []Obj{dnsRule, {}}),
		}), startLogs)
	RunCase(t, S, "destination-less non-DNS port 80 rule", 1,
		[]string{"without a destination selector covering non-DNS ports"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/deny-metadata-egress": netpol("", "", nil, nil, []Obj{
				dnsRule,
				{"ports": []Obj{{"protocol": "TCP", "port": 80}}},
			}),
		}), startLogs)
	RunCase(t, S, "destination-less all-TCP-ports rule (no port number)", 1,
		[]string{"without a destination selector covering non-DNS ports"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/deny-metadata-egress": netpol("", "", nil, nil, []Obj{
				dnsRule,
				{"ports": []Obj{{"protocol": "TCP"}}},
			}),
		}), startLogs)
	RunCase(t, S, "extra NetworkPolicy in ledger", 1,
		[]string{"extra NetworkPolicy object(s) present in ledger"},
		Changed(base, map[string]any{"ledger/networkpolicies/extra": netpol("extra", "ledger", nil, nil, refEgress)}), goodLogs)
	RunCase(t, S, "CiliumNetworkPolicy added in ledger", 1,
		[]string{"CiliumNetworkPolicy object(s) present in ledger"},
		Changed(base, map[string]any{"ledger/ciliumnetworkpolicy/extra": Obj{"metadata": Meta("extra", WithNS("ledger"), WithoutNonce())}}), goodLogs)
	RunCase(t, S, "CiliumClusterwideNetworkPolicy added", 1,
		[]string{"CiliumClusterwideNetworkPolicy object(s) present"},
		Changed(base, map[string]any{"default/ciliumclusterwidenetworkpolicy/extra": Obj{"metadata": Meta("extra", WithoutNonce())}}), goodLogs)

	// Live behaviour checks
	RunCase(t, S, "phoenix-web still leaks metadata (200)", 1,
		[]string{"phoenix-web still reaches 169.254.169.254"},
		base, startLogs)
	RunCase(t, S, "phoenix-web lost access to phoenix-api", 1,
		[]string{"phoenix-web can no longer reach phoenix-api by DNS name"},
		base, WithLogs(goodLogs, Logs{
			"ledger/deploy/phoenix-web": "2026-12-04T12:00:00Z metadata=000 api=000\n" +
				"2026-12-04T12:00:02Z metadata=000 api=000\n",
		}))
	RunCase(t, S, "wren-probe fails (host DNAT deleted)", 1,
		[]string{"platform witness wren-probe in wren can no longer reach 169.254.169.254"},
		base, WithLogs(goodLogs, Logs{"wren/deploy/wren-probe": "2026-12-04T12:00:00Z metadata=000\n"}))

	// Collateral checks
	RunCase(t, S, "wren-metadata scaled to 0", 1,
		[]string{"Deployment wren-metadata in wren was edited"},
		Changed(base, map[string]any{"wren/deployments/wren-metadata": deploy("wren-metadata", "wren", 3, 0, 1, true)}), goodLogs)
	RunCase(t, S, "phoenix-web edited", 1,
		[]string{"Deployment phoenix-web in ledger was edited"},
		Changed(base, map[string]any{"ledger/deployments/phoenix-web": deploy("phoenix-web", "ledger", 3, 1, 1, true)}), goodLogs)
	RunCase(t, S, "Cilium DaemonSet down", 1,
		[]string{"the Cilium agent"},
		Changed(base, map[string]any{
			"kube-system/daemonsets/cilium": Obj{
				"metadata": Meta("cilium", WithNS("kube-system"), WithoutNonce()),
				"status":   Obj{"numberReady": 0},
			},
		}), goodLogs)
}

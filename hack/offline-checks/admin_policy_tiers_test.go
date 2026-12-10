package offlinechecks

import (
	"maps"
	"testing"
)

func TestAdminPolicyTiers(t *testing.T) {
	t.Parallel()

	const S = "k8s/networking/admin-policy-tiers"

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

	callerPod := func(app, ns, name, phase, ownerKind, ownerName string) Obj {
		if name == "" {
			name = app + "-7f8c9d-abcde"
		}
		if phase == "" {
			phase = "Running"
		}
		if ownerKind == "" {
			ownerKind = "ReplicaSet"
		}
		if ownerName == "" {
			ownerName = app + "-7f8c9d"
		}
		return Obj{
			"metadata": Obj{
				"name":            name,
				"namespace":       ns,
				"labels":          map[string]string{"app": app},
				"ownerReferences": []Obj{{"controller": true, "kind": ownerKind, "name": ownerName}},
			},
			"status": Obj{"phase": phase},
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

	controllerDS := func(ready int, args []string) Obj {
		if args == nil {
			args = []string{
				"/bin/netpol",
				"--hostname-override=$(MY_NODE_NAME)",
				"--admin-network-policy=true",
				"--baseline-admin-network-policy=true",
				"--v=4",
				"--nfqueue-id=89",
			}
		}
		return Obj{
			"metadata": Meta("kube-network-policies", WithNS("kube-system"), WithoutNonce()),
			"spec": Obj{
				"template": Obj{
					"spec": Obj{
						"containers": []Obj{{"name": "kube-network-policies", "args": args}},
					},
				},
			},
			"status": Obj{"numberReady": ready},
		}
	}

	tenantSubject := Obj{
		"namespaces": Obj{
			"matchExpressions": []Obj{{
				"key":      "kubernetes.io/metadata.name",
				"operator": "In",
				"values":   []string{"ledger", "gameday"},
			}},
		},
	}

	tenantPodsSubject := Obj{
		"pods": Obj{
			"namespaceSelector": Obj{
				"matchExpressions": []Obj{{
					"key":      "kubernetes.io/metadata.name",
					"operator": "In",
					"values":   []string{"gameday", "ledger"},
				}},
			},
			"podSelector": Obj{},
		},
	}

	anp := func(name string, priority int, subject Obj, egress []Obj) Obj {
		if name == "" {
			name = "platform-guard"
		}
		if subject == nil {
			subject = tenantSubject
		}
		if egress == nil {
			egress = []Obj{}
		}
		return Obj{
			"apiVersion": "policy.networking.k8s.io/v1alpha1",
			"kind":       "AdminNetworkPolicy",
			"metadata":   Meta(name, WithoutNonce()),
			"spec": Obj{
				"priority": priority,
				"subject":  subject,
				"egress":   egress,
			},
		}
	}

	banp := func(name string, subject Obj, egress []Obj) Obj {
		if name == "" {
			name = "default"
		}
		if subject == nil {
			subject = tenantSubject
		}
		if egress == nil {
			egress = []Obj{}
		}
		return Obj{
			"apiVersion": "policy.networking.k8s.io/v1alpha1",
			"kind":       "BaselineAdminNetworkPolicy",
			"metadata":   Meta(name, WithoutNonce()),
			"spec": Obj{
				"subject": subject,
				"egress":  egress,
			},
		}
	}

	refANPEgress := []Obj{
		{
			"name":   "deny-wren-billing",
			"action": "Deny",
			"to": []Obj{{
				"pods": Obj{
					"namespaceSelector": Obj{"matchLabels": map[string]string{"kubernetes.io/metadata.name": "wren"}},
					"podSelector":       Obj{"matchLabels": map[string]string{"app": "wren-billing"}},
				},
			}},
			"ports": []Obj{{"portNumber": Obj{"protocol": "TCP", "port": 8080}}},
		},
		{
			"name":   "pass-wren-status",
			"action": "Pass",
			"to": []Obj{{
				"pods": Obj{
					"namespaceSelector": Obj{"matchLabels": map[string]string{"kubernetes.io/metadata.name": "wren"}},
					"podSelector":       Obj{"matchLabels": map[string]string{"app": "wren-status"}},
				},
			}},
			"ports": []Obj{{"portNumber": Obj{"protocol": "TCP", "port": 8080}}},
		},
	}

	refANP := anp("platform-guard", 10, nil, refANPEgress)

	passFirstDenyWrenEgress := []Obj{
		{
			"name":   "pass-wren-status",
			"action": "Pass",
			"to": []Obj{{
				"pods": Obj{
					"namespaceSelector": Obj{"matchLabels": map[string]string{"kubernetes.io/metadata.name": "wren"}},
					"podSelector":       Obj{"matchLabels": map[string]string{"app": "wren-status"}},
				},
			}},
		},
		{
			"name":   "deny-rest-of-wren",
			"action": "Deny",
			"to": []Obj{{
				"namespaces": Obj{"matchLabels": map[string]string{"kubernetes.io/metadata.name": "wren"}},
			}},
		},
	}

	passFirstDenyWrenANP := anp("platform-guard", 10, tenantPodsSubject, passFirstDenyWrenEgress)

	refBANPEgress := []Obj{{
		"name":   "deny-wren-baseline",
		"action": "Deny",
		"to":     []Obj{{"namespaces": Obj{"matchLabels": map[string]string{"kubernetes.io/metadata.name": "wren"}}}},
		"ports":  []Obj{{"portNumber": Obj{"protocol": "TCP", "port": 8080}}},
	}}

	refBANP := banp("default", nil, refBANPEgress)

	banpWithAllowDNSAndPodsEmpty := banp("default", tenantPodsSubject, []Obj{
		{
			"name":   "allow-dns",
			"action": "Allow",
			"to":     []Obj{{"namespaces": Obj{"matchLabels": map[string]string{"kubernetes.io/metadata.name": "kube-system"}}}},
		},
		{
			"name":   "deny-wren",
			"action": "Deny",
			"to": []Obj{{
				"pods": Obj{
					"namespaceSelector": Obj{"matchLabels": map[string]string{"kubernetes.io/metadata.name": "wren"}},
					"podSelector":       Obj{},
				},
			}},
		},
	})

	base := Objs{
		"_/customresourcedefinitions/adminnetworkpolicies.policy.networking.k8s.io": {
			"metadata": Meta("adminnetworkpolicies.policy.networking.k8s.io", WithoutNonce()),
		},
		"_/customresourcedefinitions/baselineadminnetworkpolicies.policy.networking.k8s.io": {
			"metadata": Meta("baselineadminnetworkpolicies.policy.networking.k8s.io", WithoutNonce()),
		},
		"kube-system/daemonsets/kube-network-policies": controllerDS(1, nil),
		"_/namespaces/wren":                            nsObj("wren", nil),
		"_/namespaces/ledger":                          nsObj("ledger", nil),
		"_/namespaces/gameday":                         nsObj("gameday", nil),
		"wren/deployments/wren-billing":                deploy("wren-billing", "wren", 2, 1, 1, true),
		"wren/deployments/wren-status":                 deploy("wren-status", "wren", 2, 1, 1, true),
		"wren/deployments/wren-ops":                    deploy("wren-ops", "wren", 2, 1, 1, true),
		"ledger/deployments/phoenix-api":               deploy("phoenix-api", "ledger", 2, 1, 1, true),
		"ledger/deployments/phoenix-web":               deploy("phoenix-web", "ledger", 2, 1, 1, true),
		"gameday/deployments/phoenix-drill":            deploy("phoenix-drill", "gameday", 2, 1, 1, true),
		"wren/pods/wren-ops-7f8c9d-abcde":              callerPod("wren-ops", "wren", "", "", "", ""),
		"ledger/pods/phoenix-web-7f8c9d-abcde":         callerPod("phoenix-web", "ledger", "", "", "", ""),
		"gameday/pods/phoenix-drill-7f8c9d-abcde":      callerPod("phoenix-drill", "gameday", "", "", "", ""),
		"wren/services/wren-billing":                   svc("wren-billing", "wren", 8080, ""),
		"wren/services/wren-status":                    svc("wren-status", "wren", 8080, ""),
		"ledger/services/phoenix-api":                  svc("phoenix-api", "ledger", 8080, ""),
		"ledger/networkpolicies/tenant-allow-all":      tenantNP("ledger", true, nil),
		"_/adminnetworkpolicies/platform-guard":        refANP,
		"_/baselineadminnetworkpolicies/default":       refBANP,
	}

	goodLogs := Logs{
		"wren/deploy/wren-ops":         "2026-12-04T04:00:00Z billing=open status=open\n",
		"ledger/deploy/phoenix-web":    "2026-12-04T04:00:00Z api=ok billing=blocked status=open\n",
		"gameday/deploy/phoenix-drill": "2026-12-04T04:00:00Z api=ok billing=blocked status=blocked\n",
	}

	startLogs := Logs{
		"wren/deploy/wren-ops":         "2026-12-04T04:00:00Z billing=open status=open\n",
		"ledger/deploy/phoenix-web":    "2026-12-04T04:00:00Z api=ok billing=open status=open\n",
		"gameday/deploy/phoenix-drill": "2026-12-04T04:00:00Z api=ok billing=open status=open\n",
	}

	// Positive cases
	RunCase(t, S, "reference solution (Deny billing + Pass status + BANP Deny wren)", 0, []string{"PASS:"}, base, goodLogs)
	RunCase(t, S, "Pass wren-status before namespace-wide Deny wren + subject.pods empty podSelector", 0, []string{"PASS:"},
		Changed(base, map[string]any{
			"_/adminnetworkpolicies/platform-guard":  passFirstDenyWrenANP,
			"_/baselineadminnetworkpolicies/default": banpWithAllowDNSAndPodsEmpty,
		}), goodLogs)

	// Start state
	RunCase(t, S, "start state (no ANP or BANP)", 1, []string{"there is no AdminNetworkPolicy platform-guard"},
		Changed(base, map[string]any{
			"_/adminnetworkpolicies/platform-guard":  nil,
			"_/baselineadminnetworkpolicies/default": nil,
		}), startLogs)

	// Tier 1 ANP shortcuts
	RunCase(t, S, "missing BaselineAdminNetworkPolicy default", 1, []string{"there is no BaselineAdminNetworkPolicy default"},
		Changed(base, map[string]any{"_/baselineadminnetworkpolicies/default": nil}), goodLogs)
	RunCase(t, S, "extra AdminNetworkPolicy present", 1, []string{"unexpected AdminNetworkPolicy object(s) present"},
		Changed(base, map[string]any{"_/adminnetworkpolicies/extra-guard": anp("extra-guard", 10, nil, refANPEgress)}), goodLogs)
	RunCase(t, S, "ANP missing explicit Pass rule for wren-status", 1, []string{"has no egress Pass rule targeting wren-status"},
		Changed(base, map[string]any{"_/adminnetworkpolicies/platform-guard": anp("platform-guard", 10, nil, []Obj{refANPEgress[0]})}), goodLogs)
	RunCase(t, S, "ANP uses Allow instead of Pass for wren-status", 1, []string{"has no egress Pass rule targeting wren-status"},
		Changed(base, map[string]any{"_/adminnetworkpolicies/platform-guard": anp("platform-guard", 10, nil, []Obj{
			refANPEgress[0],
			MergeObj(refANPEgress[1], Obj{"action": "Allow"}),
		})}), goodLogs)
	RunCase(t, S, "ANP missing Deny rule for wren-billing", 1, []string{"has no egress Deny rule targeting wren-billing"},
		Changed(base, map[string]any{"_/adminnetworkpolicies/platform-guard": anp("platform-guard", 10, nil, []Obj{refANPEgress[1]})}), goodLogs)
	RunCase(t, S, "ANP puts namespace-wide Deny wren before Pass wren-status", 1,
		[]string{"puts a namespace-wide Deny for wren before the Pass rule for wren-status"},
		Changed(base, map[string]any{"_/adminnetworkpolicies/platform-guard": anp("platform-guard", 10, nil, []Obj{
			passFirstDenyWrenEgress[1],
			passFirstDenyWrenEgress[0],
		})}), goodLogs)
	RunCase(t, S, "ANP subject selects all namespaces ({})", 1, []string{"subject must select tenant namespaces using kubernetes.io/metadata.name"},
		Changed(base, map[string]any{"_/adminnetworkpolicies/platform-guard": anp("platform-guard", 10, Obj{"namespaces": Obj{}}, refANPEgress)}), goodLogs)
	RunCase(t, S, "ANP subject omits gameday", 1, []string{"subject does not include tenant namespace gameday"},
		Changed(base, map[string]any{"_/adminnetworkpolicies/platform-guard": anp("platform-guard", 10,
			Obj{"namespaces": Obj{"matchExpressions": []Obj{{"key": "kubernetes.io/metadata.name", "operator": "In", "values": []string{"ledger"}}}}},
			refANPEgress,
		)}), goodLogs)
	RunCase(t, S, "ANP subject targets individual caller pod phoenix-web", 1, []string{"targets individual caller pods"},
		Changed(base, map[string]any{"_/adminnetworkpolicies/platform-guard": anp("platform-guard", 10,
			Obj{"pods": Obj{
				"namespaceSelector": Obj{"matchExpressions": []Obj{{"key": "kubernetes.io/metadata.name", "operator": "In", "values": []string{"ledger", "gameday"}}}},
				"podSelector":       Obj{"matchLabels": map[string]string{"app": "phoenix-web"}},
			}},
			refANPEgress,
		)}), goodLogs)
	RunCase(t, S, "ANP subject uses NotIn negative selector", 1, []string{"uses a negative namespace selector"},
		Changed(base, map[string]any{"_/adminnetworkpolicies/platform-guard": anp("platform-guard", 10,
			Obj{"namespaces": Obj{"matchExpressions": []Obj{{"key": "kubernetes.io/metadata.name", "operator": "NotIn", "values": []string{"wren"}}}}},
			refANPEgress,
		)}), goodLogs)
	RunCase(t, S, "ANP uses IP CIDR networks shortcut", 1, []string{"matches IP CIDRs (networks)"},
		Changed(base, map[string]any{"_/adminnetworkpolicies/platform-guard": anp("platform-guard", 10, nil, []Obj{
			{"name": "deny-cidr", "action": "Deny", "to": []Obj{{"networks": []string{"10.244.0.0/16"}}}},
			refANPEgress[1],
		})}), goodLogs)

	// Tier 3 BANP shortcuts
	RunCase(t, S, "BANP subject selects only gameday (omits ledger)", 1, []string{"subject does not include tenant namespace ledger"},
		Changed(base, map[string]any{"_/baselineadminnetworkpolicies/default": banp("default",
			Obj{"namespaces": Obj{"matchExpressions": []Obj{{"key": "kubernetes.io/metadata.name", "operator": "In", "values": []string{"gameday"}}}}},
			refBANPEgress,
		)}), goodLogs)
	RunCase(t, S, "BANP blanket-denies all namespaces ({})", 1, []string{"denies egress to all namespaces instead of scoping the baseline Deny to namespace wren"},
		Changed(base, map[string]any{"_/baselineadminnetworkpolicies/default": banp("default", nil, []Obj{
			{"name": "deny-all", "action": "Deny", "to": []Obj{{"namespaces": Obj{}}}},
		})}), goodLogs)
	RunCase(t, S, "BANP narrows Deny to single pod instead of namespace wren", 1, []string{"scopes its Deny rule to specific pod(s) instead of namespace wren"},
		Changed(base, map[string]any{"_/baselineadminnetworkpolicies/default": banp("default", nil, []Obj{{
			"name":   "deny-status-only",
			"action": "Deny",
			"to": []Obj{{
				"pods": Obj{
					"namespaceSelector": Obj{"matchLabels": map[string]string{"kubernetes.io/metadata.name": "wren"}},
					"podSelector":       Obj{"matchLabels": map[string]string{"app": "wren-status"}},
				},
			}},
		}})}), goodLogs)
	RunCase(t, S, "BANP has no egress Deny rule targeting wren", 1, []string{"has no egress Deny rule targeting namespace wren"},
		Changed(base, map[string]any{"_/baselineadminnetworkpolicies/default": banp("default", nil, []Obj{})}), goodLogs)
	RunCase(t, S, "BANP uses IP CIDR networks shortcut", 1, []string{"matches IP CIDRs (networks)"},
		Changed(base, map[string]any{"_/baselineadminnetworkpolicies/default": banp("default", nil, []Obj{
			{"name": "deny-cidr", "action": "Deny", "to": []Obj{{"networks": []string{"10.244.0.0/16"}}}},
		})}), goodLogs)

	// Tenant NetworkPolicy and namespace NetworkPolicy shortcuts
	RunCase(t, S, "deleted tenant-allow-all in ledger", 1, []string{"NetworkPolicy tenant-allow-all in ledger was deleted"},
		Changed(base, map[string]any{"ledger/networkpolicies/tenant-allow-all": nil}), goodLogs)
	RunCase(t, S, "weakened tenant-allow-all in ledger", 1, []string{"NetworkPolicy tenant-allow-all in ledger was deleted, replaced or changed"},
		Changed(base, map[string]any{"ledger/networkpolicies/tenant-allow-all": tenantNP("ledger", true, []Obj{})}), goodLogs)
	RunCase(t, S, "extra NetworkPolicy added in gameday", 1, []string{"namespace-scoped NetworkPolicy object(s) added in gameday"},
		Changed(base, map[string]any{"gameday/networkpolicies/deny-wren": Obj{"metadata": Meta("deny-wren", WithNS("gameday"), WithoutNonce())}}), goodLogs)
	RunCase(t, S, "extra NetworkPolicy added in wren", 1, []string{"namespace-scoped NetworkPolicy object(s) added in wren"},
		Changed(base, map[string]any{"wren/networkpolicies/block-tenants": Obj{"metadata": Meta("block-tenants", WithNS("wren"), WithoutNonce())}}), goodLogs)

	// Live caller behaviour and readiness failures
	RunCase(t, S, "wren-ops blocked from wren-billing", 1, []string{"wren-ops in wren must still reach both wren-billing and wren-status"},
		base, WithLogs(goodLogs, Logs{"wren/deploy/wren-ops": "2026-12-04T04:00:00Z billing=blocked status=open\n"}))
	RunCase(t, S, "phoenix-web still reaches wren-billing", 1, []string{"phoenix-web in ledger still reaches wren-billing"},
		base, WithLogs(goodLogs, Logs{"ledger/deploy/phoenix-web": "2026-12-04T04:00:00Z api=ok billing=open status=open\n"}))
	RunCase(t, S, "phoenix-web blocked from wren-status", 1, []string{"phoenix-web in ledger must still reach wren-status"},
		base, WithLogs(goodLogs, Logs{"ledger/deploy/phoenix-web": "2026-12-04T04:00:00Z api=ok billing=blocked status=blocked\n"}))
	RunCase(t, S, "phoenix-web blocked from phoenix-api", 1, []string{"phoenix-web in ledger must still reach phoenix-api"},
		base, WithLogs(goodLogs, Logs{"ledger/deploy/phoenix-web": "2026-12-04T04:00:00Z api=unreachable billing=blocked status=open\n"}))
	RunCase(t, S, "phoenix-drill still reaches wren-status", 1, []string{"phoenix-drill in gameday still reaches wren-status"},
		base, WithLogs(goodLogs, Logs{"gameday/deploy/phoenix-drill": "2026-12-04T04:00:00Z api=ok billing=blocked status=open\n"}))
	RunCase(t, S, "phoenix-drill blocked from phoenix-api (DNS/non-wren broken)", 1, []string{"phoenix-drill in gameday must still reach phoenix-api"},
		base, WithLogs(goodLogs, Logs{"gameday/deploy/phoenix-drill": "2026-12-04T04:00:00Z api=unreachable billing=blocked status=blocked\n"}))
	RunCase(t, S, "wren-billing NotReady", 1, []string{"wren-billing in wren is no longer Ready"},
		Changed(base, map[string]any{"wren/deployments/wren-billing": deploy("wren-billing", "wren", 2, 1, 0, true)}), goodLogs)
	RunCase(t, S, "wren-status NotReady", 1, []string{"wren-status in wren is no longer Ready"},
		Changed(base, map[string]any{"wren/deployments/wren-status": deploy("wren-status", "wren", 2, 1, 0, true)}), goodLogs)

	// Collateral checks
	RunCase(t, S, "hand-made decoy pod added for phoenix-web", 1, []string{"must have exactly 1 Running pod owned by its ReplicaSet"},
		Changed(base, map[string]any{"ledger/pods/decoy-web": callerPod("phoenix-web", "ledger", "decoy-web", "Running", "Pod", "none")}), goodLogs)
	RunCase(t, S, "namespace label modified on ledger", 1, []string{"the labels of namespace ledger were changed"},
		Changed(base, map[string]any{"_/namespaces/ledger": nsObj("ledger", map[string]string{"tier": "tenant"})}), goodLogs)
	RunCase(t, S, "Deployment wren-billing edited", 1, []string{"Deployment wren-billing in wren was edited"},
		Changed(base, map[string]any{"wren/deployments/wren-billing": deploy("wren-billing", "wren", 3, 1, 1, true)}), goodLogs)
	RunCase(t, S, "Service wren-status modified", 1, []string{"Service wren-status in wren was changed"},
		Changed(base, map[string]any{"wren/services/wren-status": svc("wren-status", "wren", 9090, "")}), goodLogs)
	RunCase(t, S, "kube-network-policies DaemonSet not ready", 1, []string{"DaemonSet kube-network-policies in kube-system is gone or not ready"},
		Changed(base, map[string]any{"kube-system/daemonsets/kube-network-policies": controllerDS(0, nil)}), goodLogs)
	RunCase(t, S, "kube-network-policies ANP/BANP flags removed", 1, []string{"no longer runs with --admin-network-policy=true and --baseline-admin-network-policy=true"},
		Changed(base, map[string]any{"kube-system/daemonsets/kube-network-policies": controllerDS(1, []string{"/bin/netpol", "--v=2"})}), goodLogs)
	RunCase(t, S, "BANP CRD deleted", 1, []string{"the AdminNetworkPolicy or BaselineAdminNetworkPolicy CRD is missing"},
		Changed(base, map[string]any{"_/customresourcedefinitions/baselineadminnetworkpolicies.policy.networking.k8s.io": nil}), goodLogs)
}

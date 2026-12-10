package offlinechecks

import "testing"

func TestClustersetDiscovery(t *testing.T) {
	t.Parallel()

	const S = "k8s/networking/clusterset-discovery"

	deploy := func(name, ns string, generation, replicas int) Obj {
		return Obj{
			"metadata": Meta(name, WithNS(ns), WithGen(generation)),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"availableReplicas": replicas, "updatedReplicas": replicas},
		}
	}

	svc := func(name, ns, ip string, port int, selector map[string]string, typ string) Obj {
		if selector == nil {
			selector = map[string]string{"app": name}
		}
		return Obj{
			"metadata": Meta(name, WithNS(ns), WithoutNonce()),
			"spec": Obj{
				"type":      typ,
				"clusterIP": ip,
				"selector":  selector,
				"ports":     []Obj{{"port": port}},
			},
		}
	}

	crd := func(name string, generation int, nonce bool) Obj {
		opts := []MetaOpt{WithGen(generation)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{"metadata": Meta(name, opts...)}
	}

	serviceExport := func(name, ns, valid string) Obj {
		conds := []Obj{}
		if valid != "" {
			conds = append(conds, Obj{"type": "Valid", "status": valid, "reason": "Exported", "message": "exported"})
		}
		return Obj{
			"metadata": Meta(name, WithNS(ns), WithoutNonce()),
			"status":   Obj{"conditions": conds},
		}
	}

	serviceImport := func(name, ns, typ, ip string, ports []Obj, managedBy string) Obj {
		labels := map[string]string{}
		if managedBy != "" {
			labels["wren.ledger.internal/managed-by"] = managedBy
		}
		ips := []string{}
		if ip != "" {
			ips = []string{ip}
		}
		if ports == nil {
			ports = []Obj{{"port": 8080, "protocol": "TCP"}}
		}
		return Obj{
			"metadata": Meta(name, WithNS(ns), WithoutNonce(), WithLabels(labels)),
			"spec":     Obj{"type": typ, "ips": ips, "ports": ports},
		}
	}

	const corefile = `.:53 {
    errors
    kubernetes cluster.local in-addr.arpa ip6.arpa {
       pods insecure
       fallthrough in-addr.arpa ip6.arpa
       ttl 30
    }
    forward . /etc/resolv.conf
    cache 30
}

clusterset.local:53 {
    errors
    cache 2
    forward . 10.96.53.54
}
`

	const wrenCorefile = `clusterset.local:5353 {
    errors
    file /run/mcs/clusterset.db clusterset.local {
        reload 2s
    }
}
`

	solved := Objs{
		"ledger/deployments/phoenix-api":                                   deploy("phoenix-api", "ledger", 2, 1),
		"ledger/deployments/phoenix-archive":                               deploy("phoenix-archive", "ledger", 2, 1),
		"gameday/deployments/phoenix-web":                                  deploy("phoenix-web", "gameday", 2, 1),
		"wren/deployments/wren-mcs":                                        deploy("wren-mcs", "wren", 2, 1),
		"kube-system/deployments/coredns":                                  deploy("coredns", "kube-system", 2, 2),
		"_/customresourcedefinitions/serviceexports.multicluster.x-k8s.io": crd("serviceexports.multicluster.x-k8s.io", 1, true),
		"_/customresourcedefinitions/serviceimports.multicluster.x-k8s.io": crd("serviceimports.multicluster.x-k8s.io", 1, true),
		"ledger/services/phoenix-api":                                      svc("phoenix-api", "ledger", "10.96.10.10", 8080, nil, "ClusterIP"),
		"ledger/services/phoenix-archive":                                  svc("phoenix-archive", "ledger", "10.96.10.20", 8080, nil, "ClusterIP"),
		"wren/services/wren-mcs-dns":                                       svc("wren-mcs-dns", "wren", "10.96.53.54", 53, map[string]string{"app": "wren-mcs"}, "ClusterIP"),
		"wren/configmaps/wren-mcs-dns":                                     {"metadata": Meta("wren-mcs-dns", WithNS("wren"), WithoutNonce()), "data": map[string]string{"Corefile": wrenCorefile}},
		"kube-system/configmaps/coredns":                                   {"metadata": Meta("coredns", WithNS("kube-system"), WithoutNonce()), "data": map[string]string{"Corefile": corefile}},
		"ledger/serviceexports/phoenix-api":                                serviceExport("phoenix-api", "ledger", "True"),
		"ledger/serviceimports/phoenix-api":                                serviceImport("phoenix-api", "ledger", "ClusterSetIP", "10.96.10.10", nil, "wren-mcs"),
	}

	const (
		okWeb  = "2026-12-03T12:00:00Z api=ok(phoenix-api-7b8c-a1) archive=fail(curl 6) cluster=ok\n"
		okCtrl = "2026-12-03T12:00:00Z wren-mcs: phoenix-api: ServiceImport kept (10.96.10.10:8080), published phoenix-api.ledger.svc.clusterset.local\n"
	)
	okLogs := Logs{"gameday/deploy/phoenix-web": okWeb, "wren/deploy/wren-mcs": okCtrl}

	RunCase(t, S, "the reference solution", 0, []string{"PASS: ServiceExport phoenix-api in ledger"}, solved, okLogs)

	RunCase(t, S, "the start state (no ServiceExport or ServiceImport)", 1,
		[]string{"no ServiceExport found in namespace ledger", "no ServiceImport found in namespace ledger"},
		Changed(solved, map[string]any{"ledger/serviceexports/phoenix-api": nil, "ledger/serviceimports/phoenix-api": nil}),
		Logs{
			"gameday/deploy/phoenix-web": "2026 api=fail(curl 6) archive=fail(curl 6) cluster=ok\n",
			"wren/deploy/wren-mcs":       "",
		})

	RunCase(t, S, "ServiceImport created by hand without ServiceExport", 1,
		[]string{"no ServiceExport found in namespace ledger", "was not reconciled by wren-mcs"},
		Changed(solved, map[string]any{
			"ledger/serviceexports/phoenix-api": nil,
			"ledger/serviceimports/phoenix-api": serviceImport("phoenix-api", "ledger", "ClusterSetIP", "10.96.10.10", nil, ""),
		}), okLogs)

	RunCase(t, S, "ServiceImport lacks managed-by label even with ServiceExport", 1,
		[]string{"was not reconciled by wren-mcs"},
		Changed(solved, map[string]any{
			"ledger/serviceimports/phoenix-api": serviceImport("phoenix-api", "ledger", "ClusterSetIP", "10.96.10.10", nil, ""),
		}), okLogs)

	RunCase(t, S, "ServiceExport created in gameday instead of ledger", 1,
		[]string{"unexpected ServiceExport(s) outside ledger", "no ServiceExport found in namespace ledger"},
		Changed(solved, map[string]any{
			"ledger/serviceexports/phoenix-api":  nil,
			"gameday/serviceexports/phoenix-api": serviceExport("phoenix-api", "gameday", ""),
		}), okLogs)

	RunCase(t, S, "phoenix-archive exported alongside phoenix-api", 1,
		[]string{"only phoenix-api must be exported in ledger"},
		Changed(solved, map[string]any{
			"ledger/serviceexports/phoenix-archive": serviceExport("phoenix-archive", "ledger", "True"),
			"ledger/serviceimports/phoenix-archive": serviceImport("phoenix-archive", "ledger", "ClusterSetIP", "10.96.10.20", nil, "wren-mcs"),
		}), okLogs)

	RunCase(t, S, "ServiceExport Valid condition is False", 1,
		[]string{"does not have status condition Valid=True"},
		Changed(solved, map[string]any{
			"ledger/serviceexports/phoenix-api": serviceExport("phoenix-api", "ledger", "False"),
		}), okLogs)

	RunCase(t, S, "ServiceImport wrong type Headless", 1,
		[]string{"expected ClusterSetIP"},
		Changed(solved, map[string]any{
			"ledger/serviceimports/phoenix-api": serviceImport("phoenix-api", "ledger", "Headless", "10.96.10.10", nil, "wren-mcs"),
		}), okLogs)

	RunCase(t, S, "ServiceImport wrong IP", 1,
		[]string{"expected phoenix-api ClusterIP 10.96.10.10"},
		Changed(solved, map[string]any{
			"ledger/serviceimports/phoenix-api": serviceImport("phoenix-api", "ledger", "ClusterSetIP", "10.96.99.99", nil, "wren-mcs"),
		}), okLogs)

	RunCase(t, S, "ServiceImport missing port 8080", 1,
		[]string{"does not expose port 8080"},
		Changed(solved, map[string]any{
			"ledger/serviceimports/phoenix-api": serviceImport("phoenix-api", "ledger", "ClusterSetIP", "10.96.10.10", []Obj{{"port": 9090}}, "wren-mcs"),
		}), okLogs)

	hardcodedCorefile := corefile + "\n# hosts 10.96.10.10 phoenix-api.ledger.svc.clusterset.local\n"
	RunCase(t, S, "kube-system CoreDNS Corefile hard-codes phoenix-api", 1,
		[]string{"hard-codes phoenix records"},
		Changed(solved, map[string]any{
			"kube-system/configmaps/coredns": Obj{
				"metadata": Meta("coredns", WithNS("kube-system"), WithoutNonce()),
				"data":     map[string]string{"Corefile": hardcodedCorefile},
			},
		}), okLogs)

	noForwardCorefile := ".:53 {\n    kubernetes cluster.local\n}\n"
	RunCase(t, S, "kube-system CoreDNS lost clusterset.local forward", 1,
		[]string{"lost its clusterset.local forward block"},
		Changed(solved, map[string]any{
			"kube-system/configmaps/coredns": Obj{
				"metadata": Meta("coredns", WithNS("kube-system"), WithoutNonce()),
				"data":     map[string]string{"Corefile": noForwardCorefile},
			},
		}), okLogs)

	RunCase(t, S, "kube-system CoreDNS scaled down to 1", 1,
		[]string{"CoreDNS was scaled to 1 replicas"},
		Changed(solved, map[string]any{"kube-system/deployments/coredns": deploy("coredns", "kube-system", 2, 1)}), okLogs)

	hardcodedWren := wrenCorefile + "\n# phoenix-api\n"
	RunCase(t, S, "wren-mcs-dns ConfigMap hard-codes phoenix-api", 1,
		[]string{"ConfigMap wren-mcs-dns hard-codes phoenix records"},
		Changed(solved, map[string]any{
			"wren/configmaps/wren-mcs-dns": Obj{
				"metadata": Meta("wren-mcs-dns", WithNS("wren"), WithoutNonce()),
				"data":     map[string]string{"Corefile": hardcodedWren},
			},
		}), okLogs)

	RunCase(t, S, "phoenix-web edited to call cluster.local", 1,
		[]string{"Deployment phoenix-web in gameday was edited"},
		Changed(solved, map[string]any{"gameday/deployments/phoenix-web": deploy("phoenix-web", "gameday", 3, 1)}), okLogs)

	RunCase(t, S, "wren-mcs edited", 1,
		[]string{"Deployment wren-mcs in wren was edited"},
		Changed(solved, map[string]any{"wren/deployments/wren-mcs": deploy("wren-mcs", "wren", 3, 1)}), okLogs)

	RunCase(t, S, "Service phoenix-api modified", 1,
		[]string{"Service phoenix-api in ledger was changed"},
		Changed(solved, map[string]any{"ledger/services/phoenix-api": svc("phoenix-api", "ledger", "10.96.10.10", 9090, nil, "ClusterIP")}), okLogs)

	RunCase(t, S, "MCS CRD modified", 1,
		[]string{"CRD serviceexports.multicluster.x-k8s.io was edited"},
		Changed(solved, map[string]any{"_/customresourcedefinitions/serviceexports.multicluster.x-k8s.io": crd("serviceexports.multicluster.x-k8s.io", 2, true)}), okLogs)

	RunCase(t, S, "phoenix-web still gets curl 6 for phoenix-api", 1,
		[]string{"cannot reach phoenix-api.ledger.svc.clusterset.local"},
		solved, Logs{
			"gameday/deploy/phoenix-web": "2026 api=fail(curl 6) archive=fail(curl 6) cluster=ok\n",
			"wren/deploy/wren-mcs":       okCtrl,
		})

	RunCase(t, S, "phoenix-archive unexpectedly resolves", 1,
		[]string{"phoenix-archive.ledger.svc.clusterset.local must continue to return NXDOMAIN"},
		solved, Logs{
			"gameday/deploy/phoenix-web": "2026 api=ok(phoenix-api-7b8c-a1) archive=ok cluster=ok\n",
			"wren/deploy/wren-mcs":       okCtrl,
		})

	RunCase(t, S, "wren-mcs controller log has no reconciliation entry", 1,
		[]string{"wren-mcs controller logs do not show reconciliation of phoenix-api"},
		solved, Logs{"gameday/deploy/phoenix-web": okWeb, "wren/deploy/wren-mcs": "2026 wren-mcs: idle\n"})
}

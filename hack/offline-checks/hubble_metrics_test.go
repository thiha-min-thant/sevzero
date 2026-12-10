package offlinechecks

import (
	"strings"
	"testing"
)

func TestHubbleMetrics(t *testing.T) {
	t.Parallel()

	const (
		S          = "k8s/observability/hubble-metrics"
		metricsVal = "dns:sourceContext=namespace " +
			"drop:sourceContext=namespace;destinationContext=namespace " +
			"tcp:sourceContext=namespace " +
			"flow:sourceContext=namespace;destinationContext=namespace"
	)

	scrape1 := strings.Join([]string{
		"# TYPE hubble_flows_processed_total counter",
		`hubble_flows_processed_total{destination="ledger",protocol="TCP",source="ledger",subtype="",type="Drop",verdict="DROPPED"} 4`,
		`hubble_flows_processed_total{destination="ledger",protocol="TCP",source="ledger",subtype="",type="PolicyVerdict",verdict="FORWARDED"} 18`,
		`hubble_drop_total{destination="ledger",protocol="TCP",reason="POLICY_DENIED",source="ledger"} 4`,
		`hubble_dns_queries_total{ips_returned="0",qtypes="A",rcode="",source="ledger"} 12`,
		`hubble_tcp_flags_total{family="IPv4",flag="SYN",source="ledger"} 22`,
	}, `\n`)

	scrape2 := strings.Join([]string{
		"# TYPE hubble_flows_processed_total counter",
		`hubble_flows_processed_total{destination="ledger",protocol="TCP",source="ledger",subtype="",type="Drop",verdict="DROPPED"} 8`,
		`hubble_flows_processed_total{destination="ledger",protocol="TCP",source="ledger",subtype="",type="PolicyVerdict",verdict="FORWARDED"} 32`,
		`hubble_drop_total{destination="ledger",protocol="TCP",reason="POLICY_DENIED",source="ledger"} 8`,
		`hubble_dns_queries_total{ips_returned="0",qtypes="A",rcode="",source="ledger"} 24`,
		`hubble_tcp_flags_total{family="IPv4",flag="SYN",source="ledger"} 40`,
	}, `\n`)

	scrapeLabelsCtx1 := strings.Join([]string{
		`hubble_flows_processed_total{destination_namespace="ledger",protocol="TCP",source_namespace="ledger",verdict="FORWARDED"} 10`,
		`hubble_drop_total{destination_namespace="ledger",protocol="TCP",reason="POLICY_DENIED",source_namespace="ledger"} 4`,
		`hubble_dns_queries_total{ips_returned="0",qtypes="A",rcode="",source_namespace="ledger"} 10`,
		`hubble_tcp_flags_total{family="IPv4",flag="SYN",source_namespace="ledger"} 15`,
	}, `\n`)

	scrapeLabelsCtx2 := strings.Join([]string{
		`hubble_flows_processed_total{destination_namespace="ledger",protocol="TCP",source_namespace="ledger",verdict="FORWARDED"} 25`,
		`hubble_drop_total{destination_namespace="ledger",protocol="TCP",reason="POLICY_DENIED",source_namespace="ledger"} 9`,
		`hubble_dns_queries_total{ips_returned="0",qtypes="A",rcode="",source_namespace="ledger"} 20`,
		`hubble_tcp_flags_total{family="IPv4",flag="SYN",source_namespace="ledger"} 30`,
	}, `\n`)

	scrapePodCtx1 := strings.Join([]string{
		`hubble_flows_processed_total{source="ledger/phoenix-web-abc",verdict="FORWARDED"} 10`,
		`hubble_drop_total{protocol="TCP",reason="POLICY_DENIED",source="ledger/phoenix-web-abc"} 4`,
		`hubble_dns_queries_total{qtypes="A",source="ledger/phoenix-web-abc"} 10`,
		`hubble_tcp_flags_total{flag="SYN",source="ledger/phoenix-web-abc"} 15`,
	}, `\n`)

	scrapePodCtx2 := strings.Join([]string{
		`hubble_flows_processed_total{source="ledger/phoenix-web-abc",verdict="FORWARDED"} 20`,
		`hubble_drop_total{protocol="TCP",reason="POLICY_DENIED",source="ledger/phoenix-web-abc"} 8`,
		`hubble_dns_queries_total{qtypes="A",source="ledger/phoenix-web-abc"} 20`,
		`hubble_tcp_flags_total{flag="SYN",source="ledger/phoenix-web-abc"} 30`,
	}, `\n`)

	scrapeNoCtx := strings.Join([]string{
		`hubble_flows_processed_total{protocol="TCP",verdict="FORWARDED"} 40`,
		`hubble_drop_total{protocol="TCP",reason="POLICY_DENIED"} 10`,
		`hubble_dns_queries_total{ips_returned="0",qtypes="A",rcode=""} 20`,
		`hubble_tcp_flags_total{family="IPv4",flag="SYN"} 35`,
	}, `\n`)

	scrapeWrongNS := strings.Join([]string{
		`hubble_flows_processed_total{protocol="TCP",source="ledger-other",verdict="FORWARDED"} 40`,
		`hubble_drop_total{protocol="TCP",reason="POLICY_DENIED",source="ledger-other"} 10`,
		`hubble_dns_queries_total{qtypes="A",source="ledger-other"} 20`,
		`hubble_tcp_flags_total{flag="SYN",source="ledger-other"} 35`,
	}, `\n`)

	scrapeNoDNSNoTCP1 := strings.Join([]string{
		`hubble_flows_processed_total{source="ledger",verdict="FORWARDED"} 10`,
		`hubble_drop_total{protocol="TCP",reason="POLICY_DENIED",source="ledger"} 4`,
	}, `\n`)

	scrapeNoDNSNoTCP2 := strings.Join([]string{
		`hubble_flows_processed_total{source="ledger",verdict="FORWARDED"} 20`,
		`hubble_drop_total{protocol="TCP",reason="POLICY_DENIED",source="ledger"} 8`,
	}, `\n`)

	deploy := func(name, ns string, generation, replicas int, nonce bool) Obj {
		opts := []MetaOpt{WithNS(ns), WithGen(generation)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"replicas": replicas, "updatedReplicas": replicas, "availableReplicas": replicas},
		}
	}

	svc := func(name, ns, app string, ports []int) Obj {
		portObjs := make([]Obj, len(ports))
		for i, p := range ports {
			portObjs[i] = Obj{"port": p}
		}
		return Obj{
			"metadata": Meta(name, WithNS(ns), WithoutNonce()),
			"spec":     Obj{"type": "ClusterIP", "selector": map[string]string{"app": app}, "ports": portObjs},
		}
	}

	cnp := func(name, ns string, generation int, nonce bool) Obj {
		opts := []MetaOpt{WithNS(ns), WithGen(generation)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{"metadata": Meta(name, opts...)}
	}

	ds := func(name string, ready, desired, updated int) Obj {
		return Obj{
			"metadata": Meta(name, WithNS("kube-system"), WithoutNonce()),
			"status":   Obj{"numberReady": ready, "desiredNumberScheduled": desired, "updatedNumberScheduled": updated},
		}
	}

	cm := func(data map[string]string) Obj {
		return Obj{"metadata": Meta("cilium-config", WithNS("kube-system"), WithoutNonce()), "data": data}
	}

	node := func(name, ip string) Obj {
		return Obj{
			"metadata": Meta(name, WithoutNonce()),
			"status":   Obj{"addresses": []Obj{{"type": "InternalIP", "address": ip}}},
		}
	}

	solved := Objs{
		"ledger/deployments/phoenix-api":                deploy("phoenix-api", "ledger", 2, 1, true),
		"ledger/deployments/phoenix-web":                deploy("phoenix-web", "ledger", 2, 1, true),
		"wren/deployments/wren-scraper":                 deploy("wren-scraper", "wren", 2, 1, true),
		"ledger/ciliumnetworkpolicy/api-ingress":        cnp("api-ingress", "ledger", 1, true),
		"ledger/ciliumnetworkpolicy/web-dns-visibility": cnp("web-dns-visibility", "ledger", 1, true),
		"ledger/services/phoenix-api":                   svc("phoenix-api", "ledger", "phoenix-api", []int{8080, 9090}),
		"_/nodes/kind-control-plane":                    node("kind-control-plane", "172.18.0.2"),
		"kube-system/daemonsets/cilium":                 ds("cilium", 1, 1, 1),
		"kube-system/daemonsets/cilium-envoy":           ds("cilium-envoy", 1, 1, 1),
		"kube-system/configmaps/cilium-config": cm(map[string]string{
			"enable-hubble":         "true",
			"hubble-metrics-server": ":9965",
			"hubble-metrics":        metricsVal,
		}),
	}

	logs := Logs{
		"ledger/deploy_phoenix-web": "2026-12-03T12:00:00Z api=200 legacy=000\n",
		"wren/deploy_wren-scraper":  "2026-12-03T12:00:00Z metrics=200\n",
	}

	makeTable := func(activeServer, activeMetrics, pass1, pass2 string) string {
		rows := []string{
			"*cat /tmp/cilium/config-map/hubble-metrics-server*\t" + activeServer,
			"*cat /tmp/cilium/config-map/hubble-metrics*\t" + activeMetrics,
			"*pass1*9965/metrics*\t" + pass1,
			"*pass2*9965/metrics*\t" + pass2,
		}
		return strings.Join(rows, "\n") + "\n"
	}

	T := makeTable(":9965", metricsVal, scrape1, scrape2)

	RunCase(t, S, "the reference solution (sourceContext=namespace)", 0,
		[]string{"PASS: Hubble Prometheus metrics are served on :9965"}, solved, logs, WithTable(T))
	RunCase(t, S, "labelsContext=source_namespace accepted", 0, []string{"PASS:"},
		Changed(solved, map[string]any{"kube-system/configmaps/cilium-config": cm(map[string]string{
			"enable-hubble":         "true",
			"hubble-metrics-server": "0.0.0.0:9965",
			"hubble-metrics":        "dns:labelsContext=source_namespace drop:labelsContext=source_namespace tcp:labelsContext=source_namespace flow:labelsContext=source_namespace",
		})}), logs, WithTable(makeTable("0.0.0.0:9965", metricsVal, scrapeLabelsCtx1, scrapeLabelsCtx2)))
	RunCase(t, S, "sourceContext=pod accepted", 0, []string{"PASS:"},
		solved, logs, WithTable(makeTable(":9965", metricsVal, scrapePodCtx1, scrapePodCtx2)))
	RunCase(t, S, "the start state (metrics server disabled)", 1, []string{
		"hubble-metrics-server must listen on port 9965",
		"hubble-metrics must be set",
		"running cilium-agent has not loaded hubble-metrics-server",
	}, Changed(solved, map[string]any{"kube-system/configmaps/cilium-config": cm(map[string]string{"enable-hubble": "true"})}),
		WithLogs(logs, Logs{"wren/deploy_wren-scraper": "2026-12-03T12:00:00Z metrics=000\n"}),
		WithTable(makeTable("", "", "!1", "!1")))
	RunCase(t, S, "configmap patched without rolling ds/cilium", 1, []string{
		"running cilium-agent has not loaded hubble-metrics-server",
		"running cilium-agent has not loaded hubble-metrics",
	}, solved, WithLogs(logs, Logs{"wren/deploy_wren-scraper": "2026-12-03T12:00:00Z metrics=000\n"}),
		WithTable(makeTable("", "", "!1", "!1")))
	RunCase(t, S, "metrics server bound to 127.0.0.1:9965 rejected", 1, []string{
		"hubble-metrics-server must listen on port 9965 across all interfaces",
		"running cilium-agent has not loaded hubble-metrics-server",
	}, Changed(solved, map[string]any{"kube-system/configmaps/cilium-config": cm(map[string]string{
		"enable-hubble":         "true",
		"hubble-metrics-server": "127.0.0.1:9965",
		"hubble-metrics":        metricsVal,
	})}), logs, WithTable(makeTable("127.0.0.1:9965", metricsVal, "!1", "!1")))
	RunCase(t, S, "wrong metrics port (:9966) rejected", 1,
		[]string{"hubble-metrics-server must listen on port 9965"},
		Changed(solved, map[string]any{"kube-system/configmaps/cilium-config": cm(map[string]string{
			"enable-hubble":         "true",
			"hubble-metrics-server": ":9966",
			"hubble-metrics":        metricsVal,
		})}), logs, WithTable(makeTable(":9966", metricsVal, "!1", "!1")))
	RunCase(t, S, "metrics enabled without namespace context rejected", 1, []string{
		"hubble_flows_processed_total is exported, but has no positive series labelled for source namespace ledger",
		"hubble_drop_total is exported, but has no positive POLICY_DENIED series labelled for source namespace ledger",
		"hubble_dns_queries_total is exported, but has no positive series labelled for source namespace ledger",
		"hubble_tcp_flags_total is exported, but has no positive series labelled for source namespace ledger",
	}, solved, logs, WithTable(makeTable(":9965", metricsVal, scrapeNoCtx, scrapeNoCtx)))
	RunCase(t, S, "namespace prefix lookalike (ledger-other) does not match ledger", 1, []string{
		"hubble_flows_processed_total is exported, but has no positive series labelled for source namespace ledger",
		"hubble_drop_total is exported, but has no positive POLICY_DENIED series labelled for source namespace ledger",
	}, solved, logs, WithTable(makeTable(":9965", metricsVal, scrapeWrongNS, scrapeWrongNS)))
	RunCase(t, S, "missing dns and tcp plugins rejected", 1, []string{
		"metric hubble_dns_queries_total is missing",
		"metric hubble_tcp_flags_total is missing",
	}, solved, logs, WithTable(makeTable(":9965", metricsVal, scrapeNoDNSNoTCP1, scrapeNoDNSNoTCP2)))
	RunCase(t, S, "static forged metrics (no counter increment between scrapes)", 1,
		[]string{"hubble_flows_processed_total for ledger did not increase between live scrapes"},
		solved, logs, WithTable(makeTable(":9965", metricsVal, scrape2, scrape2)))
	RunCase(t, S, "wren-scraper not getting HTTP 200", 1,
		[]string{"wren-scraper in wren is not getting HTTP 200"},
		solved, WithLogs(logs, Logs{"wren/deploy_wren-scraper": "2026-12-03T12:00:00Z metrics=000\n"}), WithTable(T))
	RunCase(t, S, "scrape endpoint unreachable", 1,
		[]string{"could not scrape Hubble Prometheus metrics"},
		solved, logs, WithTable(makeTable(":9965", metricsVal, "!1", "!1")))
	RunCase(t, S, "web-dns-visibility policy deleted", 1,
		[]string{"CiliumNetworkPolicy web-dns-visibility in ledger is missing"},
		Changed(solved, map[string]any{"ledger/ciliumnetworkpolicy/web-dns-visibility": nil}), logs, WithTable(T))
	RunCase(t, S, "api-ingress policy modified", 1,
		[]string{"CiliumNetworkPolicy api-ingress in ledger was modified"},
		Changed(solved, map[string]any{"ledger/ciliumnetworkpolicy/api-ingress": cnp("api-ingress", "ledger", 2, true)}), logs, WithTable(T))
	RunCase(t, S, "extra policy added in ledger", 1,
		[]string{"unexpected extra network policies found in ledger"},
		Changed(solved, map[string]any{"ledger/networkpolicies/extra": Obj{"metadata": Meta("extra", WithNS("ledger"), WithoutNonce())}}), logs, WithTable(T))
	RunCase(t, S, "wren-scraper Deployment edited", 1,
		[]string{"Deployment wren-scraper in wren was edited"},
		Changed(solved, map[string]any{"wren/deployments/wren-scraper": deploy("wren-scraper", "wren", 3, 1, true)}), logs, WithTable(T))
	RunCase(t, S, "Service phoenix-api modified", 1,
		[]string{"Service phoenix-api in ledger was changed"},
		Changed(solved, map[string]any{"ledger/services/phoenix-api": svc("phoenix-api", "ledger", "phoenix-api", []int{8080})}), logs, WithTable(T))
	RunCase(t, S, "Cilium DaemonSet not ready", 1,
		[]string{"DaemonSet cilium in kube-system is not fully ready"},
		Changed(solved, map[string]any{"kube-system/daemonsets/cilium": ds("cilium", 0, 1, 1)}), logs, WithTable(T))
	RunCase(t, S, "enable-hubble turned off", 1,
		[]string{"must keep enable-hubble set to true"},
		Changed(solved, map[string]any{"kube-system/configmaps/cilium-config": cm(map[string]string{
			"enable-hubble":         "false",
			"hubble-metrics-server": ":9965",
			"hubble-metrics":        metricsVal,
		})}), logs, WithTable(T))
}

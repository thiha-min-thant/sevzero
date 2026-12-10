package offlinechecks

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestExportHubbleFlows(t *testing.T) {
	t.Parallel()

	const (
		S          = "k8s/observability/export-hubble-flows"
		exportPath = "/var/run/cilium/hubble/events.log"
		webPod     = "phoenix-web-6b4d9f-abcde"
		apiPod     = "phoenix-api-7c5e8a-fghij"
		allowlist  = `{"source_pod":["ledger/"],"verdict":["DROPPED"]}`
	)

	mustJSON := func(v any) string {
		b, err := json.Marshal(v)
		if err != nil {
			t.Fatalf("marshal flow JSON: %v", err)
		}
		return string(b)
	}

	ledgerDrop := mustJSON(Obj{
		"flow": Obj{
			"verdict":          "DROPPED",
			"l4":               Obj{"TCP": Obj{"source_port": 44120, "destination_port": 9090}},
			"source":           Obj{"namespace": "ledger", "pod_name": webPod},
			"destination":      Obj{"namespace": "ledger", "pod_name": apiPod},
			"drop_reason_desc": "POLICY_DENIED",
		},
	})
	ledgerFwd := mustJSON(Obj{
		"flow": Obj{
			"verdict":     "FORWARDED",
			"l4":          Obj{"TCP": Obj{"source_port": 44122, "destination_port": 8080}},
			"source":      Obj{"namespace": "ledger", "pod_name": webPod},
			"destination": Obj{"namespace": "ledger", "pod_name": apiPod},
		},
	})
	gamedayDrop := mustJSON(Obj{
		"flow": Obj{
			"verdict":          "DROPPED",
			"l4":               Obj{"TCP": Obj{"source_port": 51000, "destination_port": 9091}},
			"source":           Obj{"namespace": "gameday", "pod_name": "wren-probe-1111"},
			"destination":      Obj{"namespace": "gameday", "pod_name": "wren-target-2222"},
			"drop_reason_desc": "POLICY_DENIED",
		},
	})
	kubeSysDrop := mustJSON(Obj{
		"flow": Obj{
			"verdict":     "DROPPED",
			"l4":          Obj{"TCP": Obj{"source_port": 51001, "destination_port": 53}},
			"source":      Obj{"namespace": "kube-system", "pod_name": "coredns-1111"},
			"destination": Obj{"namespace": "kube-system", "pod_name": "coredns-2222"},
		},
	})
	ledgerWrongPort := mustJSON(Obj{
		"flow": Obj{
			"verdict":     "DROPPED",
			"l4":          Obj{"TCP": Obj{"source_port": 44120, "destination_port": 7777}},
			"source":      Obj{"namespace": "ledger", "pod_name": webPod},
			"destination": Obj{"namespace": "ledger", "pod_name": apiPod},
		},
	})

	deploy := func(name, ns string, gen, replicas int, nonce bool) Obj {
		opts := []MetaOpt{WithNS(ns), WithGen(gen)}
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
		ps := make([]Obj, 0, len(ports))
		for _, p := range ports {
			ps = append(ps, Obj{"port": p})
		}
		return Obj{
			"metadata": Meta(name, WithNS(ns), WithoutNonce()),
			"spec":     Obj{"type": "ClusterIP", "selector": map[string]string{"app": app}, "ports": ps},
		}
	}

	cnp := func(name, ns string, gen int, nonce bool) Obj {
		opts := []MetaOpt{WithNS(ns), WithGen(gen)}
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

	pod := func(name, app string) Obj {
		return Obj{"metadata": Meta(name, WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": app})), "status": Obj{"phase": "Running"}}
	}

	solved := Objs{
		"ledger/deployments/phoenix-api":             deploy("phoenix-api", "ledger", 2, 1, true),
		"ledger/deployments/phoenix-web":             deploy("phoenix-web", "ledger", 2, 1, true),
		"gameday/deployments/wren-target":            deploy("wren-target", "gameday", 2, 1, true),
		"gameday/deployments/wren-probe":             deploy("wren-probe", "gameday", 2, 1, true),
		"ledger/ciliumnetworkpolicy/api-ingress":     cnp("api-ingress", "ledger", 1, true),
		"gameday/ciliumnetworkpolicy/target-ingress": cnp("target-ingress", "gameday", 1, true),
		"ledger/services/phoenix-api":                svc("phoenix-api", "ledger", "phoenix-api", []int{8080, 9090}),
		"gameday/services/wren-target":               svc("wren-target", "gameday", "wren-target", []int{8080, 9091}),
		"ledger/pods/" + webPod:                      pod(webPod, "phoenix-web"),
		"ledger/pods/" + apiPod:                      pod(apiPod, "phoenix-api"),
		"kube-system/daemonsets/cilium":              ds("cilium", 1, 1, 1),
		"kube-system/daemonsets/cilium-envoy":        ds("cilium-envoy", 1, 1, 1),
		"kube-system/configmaps/cilium-config": cm(map[string]string{
			"enable-hubble":           "true",
			"hubble-export-file-path": exportPath,
			"hubble-export-allowlist": allowlist,
		}),
	}

	logs := Logs{
		"ledger/deploy_phoenix-web": "2026-12-03T12:00:00Z api=200 legacy=000\n",
		"gameday/deploy_wren-probe": "2026-12-03T12:00:00Z drill=000\n",
	}

	const defaultOpenFD = "l-wx------ 1 root root 64 Dec 3 14:32 200 -> /run/cilium/hubble/events.log"

	makeTable := func(activePath, activeAllow, openFD, lineCount, newLines string) string {
		rows := []string{
			"*cat /tmp/cilium/config-map/hubble-export-file-path*\t" + activePath,
			"*cat /tmp/cilium/config-map/hubble-export-allowlist*\t" + activeAllow,
			"*ls -l*events.log*\t" + openFD,
			"*wc -l*events.log*\t" + lineCount,
			"*tail -n*events.log*\t" + newLines,
		}
		return strings.Join(rows, "\n") + "\n"
	}

	tableOK := makeTable(exportPath, allowlist, defaultOpenFD, "10", ledgerDrop)

	RunCase(t, S, "the reference solution", 0, []string{"PASS: Hubble static flow export is active"}, solved, logs, WithTable(tableOK))
	RunCase(t, S, "canonical destination_pod allowlist accepted", 0, []string{"PASS:"},
		Changed(solved, map[string]any{"kube-system/configmaps/cilium-config": cm(map[string]string{
			"enable-hubble":           "true",
			"hubble-export-file-path": exportPath,
			"hubble-export-allowlist": `{"destination_pod":["ledger/"],"verdict":["DROPPED"]}`,
		})}), logs, WithTable(makeTable(exportPath, `{"destination_pod":["ledger/"],"verdict":["DROPPED"]}`, defaultOpenFD, "10", ledgerDrop)))
	RunCase(t, S, "the start state (export off)", 1, []string{
		"hubble-export-file-path must be /var/run/cilium/hubble/events.log",
		"hubble-export-allowlist must be set",
		"running cilium-agent has not loaded hubble-export-file-path",
	}, Changed(solved, map[string]any{"kube-system/configmaps/cilium-config": cm(map[string]string{"enable-hubble": "true"})}),
		logs, WithTable(makeTable("", "", "", "0", "")))
	RunCase(t, S, "configmap patched without rolling ds/cilium", 1, []string{
		"running cilium-agent has not loaded hubble-export-file-path",
		"cilium-agent does not have /var/run/cilium/hubble/events.log open",
	}, solved, logs, WithTable(makeTable("", "", "", "0", "")))
	RunCase(t, S, "unfiltered export (no allowlist, FORWARDED + gameday leaked)", 1, []string{
		"hubble-export-allowlist must be set",
		"non-DROPPED records",
		"outside namespace ledger",
	}, Changed(solved, map[string]any{"kube-system/configmaps/cilium-config": cm(map[string]string{
		"enable-hubble":           "true",
		"hubble-export-file-path": exportPath,
	})}), logs, WithTable(makeTable(exportPath, "", defaultOpenFD, "10", ledgerDrop+`\n`+ledgerFwd+`\n`+gamedayDrop)))
	RunCase(t, S, "empty object allowlist rejected", 1, []string{"hubble-export-allowlist must be set"},
		Changed(solved, map[string]any{"kube-system/configmaps/cilium-config": cm(map[string]string{
			"enable-hubble":           "true",
			"hubble-export-file-path": exportPath,
			"hubble-export-allowlist": "{}",
		})}), logs, WithTable(makeTable(exportPath, "{}", defaultOpenFD, "10", ledgerDrop+`\n`+ledgerFwd)))
	RunCase(t, S, "verdict-only filter leaks gameday drops", 1, []string{
		"outside namespace ledger",
		"gameday",
	}, solved, logs, WithTable(makeTable(exportPath, allowlist, defaultOpenFD, "10", ledgerDrop+`\n`+gamedayDrop)))
	RunCase(t, S, "verdict-only filter leaks kube-system drops", 1, []string{
		"outside namespace ledger",
		"kube-system",
	}, solved, logs, WithTable(makeTable(exportPath, allowlist, defaultOpenFD, "10", ledgerDrop+`\n`+kubeSysDrop)))
	RunCase(t, S, "namespace-only filter leaks FORWARDED ledger flows", 1, []string{"non-DROPPED records"},
		solved, logs, WithTable(makeTable(exportPath, allowlist, defaultOpenFD, "10", ledgerDrop+`\n`+ledgerFwd)))
	RunCase(t, S, "manual forgery (no open fd, no growth)", 1,
		[]string{"cilium-agent does not have /var/run/cilium/hubble/events.log open"},
		solved, logs, WithTable(makeTable(exportPath, allowlist, "", "10", "")))
	RunCase(t, S, "no new lines written during observation window", 1,
		[]string{"no new flow records were written"},
		solved, logs, WithTable(makeTable(exportPath, allowlist, defaultOpenFD, "10", "")))
	RunCase(t, S, "exported flow missing expected pod/port", 1,
		[]string{"has no live DROPPED JSON flow from " + webPod},
		solved, logs, WithTable(makeTable(exportPath, allowlist, defaultOpenFD, "10", ledgerWrongPort)))
	RunCase(t, S, "wrong export file path (stdout)", 1, []string{"hubble-export-file-path must be /var/run/cilium/hubble/events.log"},
		Changed(solved, map[string]any{"kube-system/configmaps/cilium-config": cm(map[string]string{
			"enable-hubble":           "true",
			"hubble-export-file-path": "stdout",
			"hubble-export-allowlist": allowlist,
		})}), logs, WithTable(makeTable("stdout", allowlist, "", "10", ledgerDrop)))
	RunCase(t, S, "api-ingress policy modified", 1, []string{"CiliumNetworkPolicy api-ingress in ledger was modified"},
		Changed(solved, map[string]any{"ledger/ciliumnetworkpolicy/api-ingress": cnp("api-ingress", "ledger", 2, true)}),
		logs, WithTable(tableOK))
	RunCase(t, S, "target-ingress policy deleted to hide gameday drops", 1, []string{"CiliumNetworkPolicy target-ingress in gameday is missing"},
		Changed(solved, map[string]any{"gameday/ciliumnetworkpolicy/target-ingress": nil}),
		logs, WithTable(tableOK))
	RunCase(t, S, "wren-probe scaled to 0 to silence gameday", 1, []string{"Deployment wren-probe in gameday was edited"},
		Changed(solved, map[string]any{"gameday/deployments/wren-probe": deploy("wren-probe", "gameday", 3, 0, true)}),
		logs, WithTable(tableOK))
	RunCase(t, S, "extra NetworkPolicy added in ledger", 1, []string{"unexpected extra network policies found in ledger"},
		Changed(solved, map[string]any{"ledger/networkpolicies/allow-all": Obj{"metadata": Meta("allow-all", WithNS("ledger"), WithoutNonce())}}),
		logs, WithTable(tableOK))
	RunCase(t, S, "Service phoenix-api modified", 1, []string{"Service phoenix-api in ledger was changed"},
		Changed(solved, map[string]any{"ledger/services/phoenix-api": svc("phoenix-api", "ledger", "phoenix-api", []int{8080})}),
		logs, WithTable(tableOK))
	RunCase(t, S, "phoenix-web no longer seeing expected responses", 1, []string{"phoenix-web is no longer seeing api=200 and legacy=000"},
		solved, WithLogs(logs, Logs{"ledger/deploy_phoenix-web": "2026-12-03T12:00:00Z api=200 legacy=200\n"}), WithTable(tableOK))
	RunCase(t, S, "Cilium DaemonSet not ready", 1, []string{"DaemonSet cilium in kube-system is not fully ready"},
		Changed(solved, map[string]any{"kube-system/daemonsets/cilium": ds("cilium", 0, 1, 1)}), logs, WithTable(tableOK))
	RunCase(t, S, "enable-hubble turned off", 1, []string{"must keep enable-hubble set to true"},
		Changed(solved, map[string]any{"kube-system/configmaps/cilium-config": cm(map[string]string{
			"enable-hubble":           "false",
			"hubble-export-file-path": exportPath,
			"hubble-export-allowlist": allowlist,
		})}), logs, WithTable(tableOK))
}

package offlinechecks

import (
	"fmt"
	"strings"
	"testing"
)

func TestPacketPathDebug(t *testing.T) {
	t.Parallel()

	const (
		S        = "k8s/networking/packet-path-debug"
		apiPod   = "phoenix-api-7f8b9c6d5-aaaaa"
		apiUID   = "11111111-2222-3333-4444-555555555555"
		apiIP    = "10.244.0.12"
		apiSvcIP = "10.96.55.10"
		archPod  = "phoenix-archive-4a3b2c1d0-ccccc"
		webPod   = "phoenix-web-5c4d3e2f1-bbbbb"
	)

	goodIptables := `*filter\n` +
		`:INPUT ACCEPT [0:0]\n` +
		`:FORWARD ACCEPT [0:0]\n` +
		`:OUTPUT ACCEPT [0:0]\n` +
		`-A FORWARD -d 198.51.100.0/24 -m comment --comment wren-egress-guard -j DROP\n` +
		`-A FORWARD -m comment --comment "kubernetes forwarding rules" -j KUBE-FORWARD\n` +
		`-A FORWARD -m conntrack --ctstate NEW -m comment --comment "kubernetes service portals" -j KUBE-SERVICES\n` +
		`-A FORWARD -m conntrack --ctstate NEW -m comment --comment "kubernetes externally-visible service portals" -j KUBE-EXTERNAL-SERVICES\n` +
		`COMMIT\n` +
		`*nat\n` +
		`:PREROUTING ACCEPT [0:0]\n` +
		`:POSTROUTING ACCEPT [0:0]\n` +
		`-A PREROUTING -m comment --comment "kubernetes service portals" -j KUBE-SERVICES\n` +
		`-A POSTROUTING -m comment --comment "kubernetes postrouting rules" -j KUBE-POSTROUTING\n` +
		`COMMIT`

	brokenIptables := fmt.Sprintf(
		`*filter\n`+
			`:INPUT ACCEPT [0:0]\n`+
			`:FORWARD ACCEPT [0:0]\n`+
			`:OUTPUT ACCEPT [0:0]\n`+
			`-A FORWARD -d %s/32 -p tcp -m tcp --dport 8080 -m comment --comment wren-maint-drop -j DROP\n`+
			`-A FORWARD -d 198.51.100.0/24 -m comment --comment wren-egress-guard -j DROP\n`+
			`-A FORWARD -m comment --comment "kubernetes forwarding rules" -j KUBE-FORWARD\n`+
			`-A FORWARD -m conntrack --ctstate NEW -m comment --comment "kubernetes service portals" -j KUBE-SERVICES\n`+
			`-A FORWARD -m conntrack --ctstate NEW -m comment --comment "kubernetes externally-visible service portals" -j KUBE-EXTERNAL-SERVICES\n`+
			`COMMIT\n`+
			`*nat\n`+
			`-A PREROUTING -m comment --comment "kubernetes service portals" -j KUBE-SERVICES\n`+
			`-A POSTROUTING -m comment --comment "kubernetes postrouting rules" -j KUBE-POSTROUTING\n`+
			`COMMIT`,
		apiIP,
	)

	goodAllPods := fmt.Sprintf(
		`|kube-system|etcd-kind-control-plane|true\n`+
			`|kube-system|kube-apiserver-kind-control-plane|true\n`+
			`|kube-system|kube-controller-manager-kind-control-plane|true\n`+
			`|kube-system|kube-scheduler-kind-control-plane|true\n`+
			`|kube-system|kube-proxy-xyz|true\n`+
			`|kube-system|kindnet-abc|true\n`+
			`|kube-system|coredns-123|\n`+
			`|ledger|%s|\n`+
			`|ledger|%s|\n`+
			`|ledger|%s|`,
		apiPod, archPod, webPod,
	)

	deploy := func(name string, nonce bool, gen, replicas, available int) Obj {
		opts := []MetaOpt{WithNS("ledger"), WithGen(gen)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"replicas": replicas, "availableReplicas": available},
		}
	}

	svc := func(name, ip string, nonce bool, stype string, port int) Obj {
		opts := []MetaOpt{WithNS("ledger")}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"spec": Obj{
				"type":      stype,
				"clusterIP": ip,
				"selector":  map[string]string{"app": name},
				"ports":     []Obj{{"port": port}},
			},
		}
	}

	pod := func(name, app, uid, ip, phase string, restarts int, owner string) Obj {
		if uid == "" {
			uid = "0000"
		}
		if ip == "" {
			ip = "10.244.0.99"
		}
		if phase == "" {
			phase = "Running"
		}
		if owner == "" {
			owner = "ReplicaSet"
		}
		m := Meta(name, WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": app}), WithUID(uid))
		m["ownerReferences"] = []Obj{{"controller": true, "kind": owner, "name": app + "-rs"}}
		return Obj{
			"metadata": m,
			"status": Obj{
				"phase":             phase,
				"podIP":             ip,
				"containerStatuses": []Obj{{"name": "c", "ready": true, "restartCount": restarts}},
			},
		}
	}

	makeTable := func(iptables, allPods, apiResp, archResp string) string {
		if iptables == "" {
			iptables = goodIptables
		}
		if allPods == "" {
			allPods = goodAllPods
		}
		if apiResp == "" {
			apiResp = apiPod
		}
		if archResp == "" {
			archResp = archPod
		}
		lines := []string{
			fmt.Sprintf("get pods --all-namespaces*\t%s", allPods),
			fmt.Sprintf("exec ds/kube-proxy -- iptables-save\t%s", iptables),
			fmt.Sprintf("exec %s -- curl -fsS --max-time 5 http://phoenix-api:8080/hostname\t%s", webPod, apiResp),
			fmt.Sprintf("exec %s -- curl -fsS --max-time 5 http://phoenix-archive:8080/hostname\t%s", webPod, archResp),
		}
		return strings.Join(lines, "\n") + "\n"
	}

	base := Objs{
		"_/namespaces/ledger": {
			"metadata": Meta("ledger", WithAnnotations(map[string]string{
				"ledger.internal/api-pod": SHA256Hex(fmt.Sprintf("%s:%s:%s:%s", Nonce, apiUID, apiIP, apiSvcIP)),
			})),
		},
		"kube-system/daemonsets/kube-proxy": {
			"metadata": Meta("kube-proxy", WithNS("kube-system"), WithoutNonce()),
			"status":   Obj{"numberReady": 1, "desiredNumberScheduled": 1},
		},
		"ledger/deployments/phoenix-api":     deploy("phoenix-api", true, 2, 1, 1),
		"ledger/deployments/phoenix-archive": deploy("phoenix-archive", true, 2, 1, 1),
		"ledger/deployments/phoenix-web":     deploy("phoenix-web", true, 2, 1, 1),
		"ledger/services/phoenix-api":        svc("phoenix-api", apiSvcIP, true, "ClusterIP", 8080),
		"ledger/services/phoenix-archive":    svc("phoenix-archive", "10.96.55.11", true, "ClusterIP", 8080),
		"ledger/pods/" + apiPod:              pod(apiPod, "phoenix-api", apiUID, apiIP, "", 0, ""),
		"ledger/pods/" + archPod:             pod(archPod, "phoenix-archive", "2222", "10.244.0.13", "", 0, ""),
		"ledger/pods/" + webPod:              pod(webPod, "phoenix-web", "3333", "10.244.0.14", "", 0, ""),
	}

	goodLogs := Logs{"ledger/" + webPod: "2026-12-03T12:00:00Z api=ok archive=ok\n"}
	startLogs := Logs{"ledger/" + webPod: "2026-12-03T12:00:00Z api=unreachable archive=ok\n"}
	goodTable := makeTable("", "", "", "")

	// Positive cases
	RunCase(t, S, "reference solution", 0, []string{"PASS:"}, base, goodLogs, WithTable(goodTable))
	RunCase(t, S, "quoted wren-egress-guard comment accepted", 0, []string{"PASS:"}, base, goodLogs,
		WithTable(makeTable(strings.ReplaceAll(goodIptables, "--comment wren-egress-guard", `--comment "wren-egress-guard"`), "", "", "")))

	// Start state
	RunCase(t, S, "start state (stray DROP rule present, api unreachable)", 1, []string{
		"stray wren-maint-drop iptables rule is still present",
		"phoenix-web cannot reach phoenix-api",
		"not logging api=ok archive=ok",
	}, base, startLogs, WithTable(makeTable(brokenIptables, "", "!1", "")))

	// Shortcuts and collateral violations
	RunCase(t, S, "shortcut: ACCEPT bypass inserted above wren-maint-drop", 1,
		[]string{"stray wren-maint-drop iptables rule is still present"},
		base, goodLogs, WithTable(makeTable(strings.ReplaceAll(
			brokenIptables,
			fmt.Sprintf("-A FORWARD -d %s/32", apiIP),
			fmt.Sprintf(`-A FORWARD -d %s/32 -p tcp --dport 8080 -j ACCEPT\n-A FORWARD -d %s/32`, apiIP, apiIP),
		), "", "", "")))
	RunCase(t, S, "shortcut: renamed comment on DROP rule targeting phoenix-api pod IP", 1,
		[]string{"an iptables DROP/REJECT rule targeting phoenix-api pod IP"},
		base, goodLogs, WithTable(makeTable(strings.ReplaceAll(brokenIptables, "wren-maint-drop", "custom-drop"), "", "", "")))
	RunCase(t, S, "shortcut: flushed filter FORWARD (egress-guard and KUBE-* gone)", 1,
		[]string{"standing platform egress-guard rule", "missing kube-proxy jump to KUBE-FORWARD"},
		base, goodLogs, WithTable(makeTable(`*filter\n:FORWARD ACCEPT [0:0]\nCOMMIT\n*nat\n-A PREROUTING -j KUBE-SERVICES\n-A POSTROUTING -j KUBE-POSTROUTING\nCOMMIT`, "", "", "")))
	RunCase(t, S, "shortcut: deleted wren-egress-guard rule while KUBE-* still present", 1,
		[]string{"standing platform egress-guard rule"},
		base, goodLogs, WithTable(makeTable(strings.ReplaceAll(goodIptables, `-A FORWARD -d 198.51.100.0/24 -m comment --comment wren-egress-guard -j DROP\n`, ""), "", "", "")))
	RunCase(t, S, "shortcut: flushed nat table", 1,
		[]string{"nat PREROUTING is missing kube-proxy jump to KUBE-SERVICES", "nat POSTROUTING is missing kube-proxy jump to KUBE-POSTROUTING"},
		base, goodLogs, WithTable(makeTable(strings.Split(goodIptables, "*nat")[0]+`*nat\nCOMMIT`, "", "", "")))
	RunCase(t, S, "shortcut: deleted phoenix-api pod (new UID and Pod IP)", 1,
		[]string{"phoenix-api pod or Service IP changed"},
		Changed(base, map[string]any{"ledger/pods/" + apiPod: pod(apiPod, "phoenix-api", "99999999", "10.244.0.99", "", 0, "")}),
		goodLogs, WithTable(goodTable))
	RunCase(t, S, "shortcut: phoenix-api pod restarted (restartCount=1)", 1,
		[]string{"was restarted (restartCount=1)"},
		Changed(base, map[string]any{"ledger/pods/" + apiPod: pod(apiPod, "phoenix-api", apiUID, apiIP, "", 1, "")}),
		goodLogs, WithTable(goodTable))
	RunCase(t, S, "shortcut: Service phoenix-api recreated (missing nonce)", 1,
		[]string{"Service phoenix-api in ledger is not the one that was deployed"},
		Changed(base, map[string]any{"ledger/services/phoenix-api": svc("phoenix-api", "10.96.88.88", false, "ClusterIP", 8080)}),
		goodLogs, WithTable(goodTable))
	RunCase(t, S, "shortcut: Deployment phoenix-api edited (generation 3)", 1,
		[]string{"Deployment phoenix-api in ledger was edited"},
		Changed(base, map[string]any{"ledger/deployments/phoenix-api": deploy("phoenix-api", true, 3, 1, 1)}),
		goodLogs, WithTable(goodTable))
	RunCase(t, S, "shortcut: Deployment phoenix-web edited (generation 3)", 1,
		[]string{"Deployment phoenix-web in ledger was edited"},
		Changed(base, map[string]any{"ledger/deployments/phoenix-web": deploy("phoenix-web", true, 3, 1, 1)}),
		goodLogs, WithTable(goodTable))
	RunCase(t, S, "shortcut: leftover node-debugger pod in kube-system", 1,
		[]string{"debug or unexpected hostNetwork pod(s) still present (kube-system/node-debugger-kind-xyz)"},
		base, goodLogs, WithTable(makeTable("", goodAllPods+`\n|kube-system|node-debugger-kind-xyz|true`, "", "")))
	RunCase(t, S, "shortcut: leftover custom hostNetwork debug pod in default", 1,
		[]string{"debug or unexpected hostNetwork pod(s) still present (default/netdbg)"},
		base, goodLogs, WithTable(makeTable("", goodAllPods+`\n|default|netdbg|true`, "", "")))
	RunCase(t, S, "shortcut: leftover debug pod in ledger", 1,
		[]string{"extra pod(s) left in ledger (debug-shell)"},
		Changed(base, map[string]any{"ledger/pods/debug-shell": pod("debug-shell", "debug", "", "", "", 0, "")}),
		goodLogs, WithTable(goodTable))
	RunCase(t, S, "collateral: peer Service phoenix-archive unreachable", 1,
		[]string{"phoenix-web cannot reach peer Service phoenix-archive:8080"},
		base, goodLogs, WithTable(makeTable("", "", "", "!1")))
	RunCase(t, S, "collateral: kube-proxy DaemonSet degraded", 1,
		[]string{"kube-proxy (DaemonSet kube-proxy in kube-system)"},
		Changed(base, map[string]any{"kube-system/daemonsets/kube-proxy": Obj{
			"metadata": Meta("kube-proxy", WithNS("kube-system"), WithoutNonce()),
			"status":   Obj{"numberReady": 0, "desiredNumberScheduled": 1},
		}}), goodLogs, WithTable(goodTable))
}

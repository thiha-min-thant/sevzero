package offlinechecks

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestMultiInterfacePod(t *testing.T) {
	t.Parallel()

	const (
		S      = "k8s/networking/multi-interface-pod"
		apiPod = "phoenix-api-7f8b9c6d5-aaaaa"
		webPod = "phoenix-web-5c4d3e2f1-bbbbb"

		peerCfg = "{\n" +
			"  \"cniVersion\": \"0.3.1\",\n" +
			"  \"type\": \"ptp\",\n" +
			"  \"ipam\": {\n" +
			"    \"type\": \"host-local\",\n" +
			"    \"subnet\": \"192.168.50.0/24\",\n" +
			"    \"rangeStart\": \"192.168.50.10\",\n" +
			"    \"rangeEnd\": \"192.168.50.10\"\n" +
			"  }\n" +
			"}"

		goodNADCfg = "{\n" +
			"  \"cniVersion\": \"0.3.1\",\n" +
			"  \"type\": \"ptp\",\n" +
			"  \"ipam\": {\n" +
			"    \"type\": \"host-local\",\n" +
			"    \"subnet\": \"192.168.50.0/24\",\n" +
			"    \"rangeStart\": \"192.168.50.20\",\n" +
			"    \"rangeEnd\": \"192.168.50.50\"\n" +
			"  }\n" +
			"}"
	)

	scenarioDir := filepath.Join(Repo, "scenarios", S)

	loadManifest := func(relPath string) Obj {
		t.Helper()
		cmd := exec.Command(filepath.Join(Here, "bin", "kubectl"), "create", "--dry-run=client", "-f", filepath.Join(scenarioDir, relPath), "-o", "jsonpath={@}")
		cmd.Env = append(os.Environ(), "FAKE_STATE="+t.TempDir())
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("loadManifest %s: %v\n%s", relPath, err, string(out))
		}
		var obj Obj
		if err := json.Unmarshal(out, &obj); err != nil {
			t.Fatalf("unmarshal %s: %v\n%s", relPath, err, string(out))
		}
		return obj
	}

	cloneObj := func(src Obj) Obj {
		raw, err := json.Marshal(src)
		if err != nil {
			t.Fatalf("marshal clone: %v", err)
		}
		var dst Obj
		if err := json.Unmarshal(raw, &dst); err != nil {
			t.Fatalf("unmarshal clone: %v", err)
		}
		return dst
	}

	webManifest := loadManifest(filepath.Join("manifests", "20-phoenix-web.yaml"))

	type webDeployOpts struct {
		noNonce        bool
		replicas       int
		available      int
		nets           string
		noNets         bool
		image          string
		cmd            string
		extraContainer bool
	}

	webDeploy := func(o webDeployOpts) Obj {
		if o.replicas == 0 {
			o.replicas = 1
		}
		if o.available == 0 {
			o.available = 1
		}
		if o.nets == "" && !o.noNets {
			o.nets = "ledger-storage-net"
		}
		obj := cloneObj(webManifest)
		metaOpts := []MetaOpt{WithNS("ledger"), WithGen(3)}
		if o.noNonce {
			metaOpts = append(metaOpts, WithoutNonce())
		}
		obj["metadata"] = Meta("phoenix-web", metaOpts...)
		spec := obj["spec"].(map[string]any)
		spec["replicas"] = o.replicas
		obj["status"] = Obj{"replicas": o.replicas, "updatedReplicas": o.replicas, "availableReplicas": o.available}
		tmpl := spec["template"].(map[string]any)
		tmplMeta := tmpl["metadata"].(map[string]any)
		if !o.noNets {
			ann, ok := tmplMeta["annotations"].(map[string]any)
			if !ok || ann == nil {
				ann = map[string]any{}
				tmplMeta["annotations"] = ann
			}
			ann["k8s.v1.cni.cncf.io/networks"] = o.nets
		}
		tmplSpec := tmpl["spec"].(map[string]any)
		containers := tmplSpec["containers"].([]any)
		c0 := containers[0].(map[string]any)
		if o.image != "" {
			c0["image"] = o.image
		}
		if o.cmd != "" {
			c0["command"].([]any)[2] = o.cmd
		}
		if o.extraContainer {
			tmplSpec["containers"] = append(containers, Obj{"name": "sidecar", "image": "quay.io/curl/curl:8.22.0"})
		}
		return obj
	}

	apiDeploy := func(nonce bool, gen, replicas, available int) Obj {
		opts := []MetaOpt{WithNS("ledger"), WithGen(gen)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta("phoenix-api", opts...),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"replicas": replicas, "updatedReplicas": replicas, "availableReplicas": available},
		}
	}

	podObj := func(name, app, phase, owner string, netStatus []Obj) Obj {
		if phase == "" {
			phase = "Running"
		}
		if owner == "" {
			owner = "ReplicaSet"
		}
		var ann map[string]string
		if netStatus != nil {
			b, err := json.Marshal(netStatus)
			if err != nil {
				t.Fatalf("marshal netStatus: %v", err)
			}
			ann = map[string]string{"k8s.v1.cni.cncf.io/network-status": string(b)}
		}
		m := Meta(name, WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": app}), WithAnnotations(ann))
		m["ownerReferences"] = []Obj{{"controller": true, "kind": owner, "name": app + "-rs"}}
		return Obj{"metadata": m, "status": Obj{"phase": phase}}
	}

	goodStatus := []Obj{
		{"name": "kindnet", "interface": "eth0", "ips": []string{"10.244.0.15"}, "default": true},
		{"name": "ledger/ledger-storage-net", "interface": "net1", "ips": []string{"192.168.50.20"}},
	}

	makeTable := func(eth0, net1, net1Resp, eth0Resp string) string {
		if eth0 == "" {
			eth0 = "2: eth0 inet 10.244.0.15/24 brd 10.244.0.255 scope global eth0"
		}
		if net1 == "" {
			net1 = "3: net1 inet 192.168.50.20/24 brd 192.168.50.255 scope global net1"
		}
		if net1Resp == "" {
			net1Resp = apiPod
		}
		if eth0Resp == "" {
			eth0Resp = apiPod
		}
		lines := []string{
			fmt.Sprintf("exec %s -- ip -4 -o addr show dev eth0\t%s", webPod, eth0),
			fmt.Sprintf("exec %s -- ip -4 -o addr show dev net1\t%s", webPod, net1),
			fmt.Sprintf("exec %s -- curl -fsS --max-time 5 --interface net1 http://192.168.50.10:8080/hostname\t%s", webPod, net1Resp),
			fmt.Sprintf("exec %s -- curl -fsS --max-time 5 --interface eth0 http://phoenix-api:8080/hostname\t%s", webPod, eth0Resp),
		}
		return strings.Join(lines, "\n") + "\n"
	}

	base := Objs{
		"_/namespaces/ledger": {
			"metadata": Meta("ledger", WithAnnotations(map[string]string{
				"ledger.internal/storage-peer": SHA256Hex(Nonce + ":" + peerCfg),
			})),
		},
		"_/customresourcedefinitions/network-attachment-definitions.k8s.cni.cncf.io": {
			"metadata": Meta("network-attachment-definitions.k8s.cni.cncf.io", WithoutNonce()),
		},
		"kube-system/daemonsets/kube-multus-ds": {
			"metadata": Meta("kube-multus-ds", WithNS("kube-system"), WithoutNonce()),
			"status":   Obj{"numberReady": 1, "desiredNumberScheduled": 1},
		},
		"ledger/net-attach-def/storage-peer": {
			"metadata": Meta("storage-peer", WithNS("ledger"), WithGen(1)),
			"spec":     Obj{"config": peerCfg},
		},
		"ledger/net-attach-def/ledger-storage-net": {
			"metadata": Meta("ledger-storage-net", WithNS("ledger"), WithoutNonce(), WithGen(1)),
			"spec":     Obj{"config": goodNADCfg},
		},
		"ledger/deployments/phoenix-api": apiDeploy(true, 2, 1, 1),
		"ledger/services/phoenix-api": {
			"metadata": Meta("phoenix-api", WithNS("ledger"), WithoutNonce()),
			"spec":     Obj{"type": "ClusterIP", "selector": map[string]string{"app": "phoenix-api"}, "ports": []Obj{{"port": 8080}}},
		},
		"ledger/deployments/phoenix-web": webDeploy(webDeployOpts{}),
		"ledger/pods/" + apiPod:          podObj(apiPod, "phoenix-api", "", "", nil),
		"ledger/pods/" + webPod:          podObj(webPod, "phoenix-web", "", "", goodStatus),
	}

	goodLogs := Logs{"ledger/" + webPod: "2026-12-03T12:00:00Z primary=ok storage=ok\n"}
	startLogs := Logs{"ledger/" + webPod: "2026-12-03T12:00:00Z primary=ok storage=unreachable\n"}
	goodTable := makeTable("", "", "", "")

	// Positive cases
	RunCase(t, S, "reference solution", 0, []string{"PASS:"}, base, goodLogs, WithTable(goodTable))
	RunCase(t, S, "JSON array annotation form", 0, []string{"PASS:"},
		Changed(base, map[string]any{"ledger/deployments/phoenix-web": webDeploy(webDeployOpts{nets: `[{"name":"ledger-storage-net","interface":"net1"}]`})}),
		goodLogs, WithTable(goodTable))
	RunCase(t, S, "namespace-qualified annotation ledger/ledger-storage-net", 0, []string{"PASS:"},
		Changed(base, map[string]any{"ledger/deployments/phoenix-web": webDeploy(webDeployOpts{nets: "ledger/ledger-storage-net"})}),
		goodLogs, WithTable(goodTable))
	RunCase(t, S, "ranges-array host-local IPAM syntax", 0, []string{"PASS:"},
		Changed(base, map[string]any{"ledger/net-attach-def/ledger-storage-net": Obj{
			"metadata": Meta("ledger-storage-net", WithNS("ledger"), WithoutNonce(), WithGen(1)),
			"spec":     Obj{"config": `{"cniVersion":"0.3.1","type":"ptp","ipam":{"type":"host-local","ranges":[[{"subnet":"192.168.50.0/24","rangeStart":"192.168.50.20","rangeEnd":"192.168.50.50"}]]}}`},
		}}), goodLogs, WithTable(goodTable))

	// Start state
	RunCase(t, S, "start state (no ledger-storage-net, no annotation, no net1)", 1, []string{
		"there is no NetworkAttachmentDefinition ledger-storage-net",
		"has no k8s.v1.cni.cncf.io/networks pod template annotation",
		"net1 does not have an IPv4 address",
	}, Changed(base, map[string]any{
		"ledger/net-attach-def/ledger-storage-net": nil,
		"ledger/deployments/phoenix-web":           webDeploy(webDeployOpts{noNets: true}),
		"ledger/pods/" + webPod:                    podObj(webPod, "phoenix-web", "", "", []Obj{goodStatus[0]}),
	}), startLogs, WithTable(makeTable("", "!1", "!1", "")))

	// Shortcuts and config errors
	RunCase(t, S, "Multus DaemonSet scaled to 0", 1, []string{"Multus (DaemonSet kube-multus-ds in kube-system)"},
		Changed(base, map[string]any{"kube-system/daemonsets/kube-multus-ds": Obj{
			"metadata": Meta("kube-multus-ds", WithNS("kube-system"), WithoutNonce()),
			"status":   Obj{"numberReady": 0, "desiredNumberScheduled": 1},
		}}), goodLogs, WithTable(goodTable))
	RunCase(t, S, "Multus CRD deleted", 1, []string{"CRD network-attachment-definitions.k8s.cni.cncf.io is missing"},
		Changed(base, map[string]any{"_/customresourcedefinitions/network-attachment-definitions.k8s.cni.cncf.io": nil}),
		goodLogs, WithTable(goodTable))
	RunCase(t, S, "phoenix-web command changed to call phoenix-api over eth0", 1, []string{"phoenix-web's command was changed"},
		Changed(base, map[string]any{"ledger/deployments/phoenix-web": webDeploy(webDeployOpts{cmd: "while true; do echo primary=ok storage=ok; sleep 3; done"})}),
		goodLogs, WithTable(goodTable))
	RunCase(t, S, "phoenix-web deleted and recreated (missing nonce)", 1, []string{"Deployment phoenix-web in ledger is not the one that was deployed"},
		Changed(base, map[string]any{"ledger/deployments/phoenix-web": webDeploy(webDeployOpts{noNonce: true})}),
		goodLogs, WithTable(goodTable))
	RunCase(t, S, "phoenix-web attaches storage-peer instead of ledger-storage-net", 1, []string{"does not attach ledger-storage-net"},
		Changed(base, map[string]any{"ledger/deployments/phoenix-web": webDeploy(webDeployOpts{nets: "storage-peer"})}),
		goodLogs, WithTable(goodTable))
	RunCase(t, S, "wrong subnet 192.168.60.0/24 in NAD", 1, []string{"must use subnet 192.168.50.0/24"},
		Changed(base, map[string]any{"ledger/net-attach-def/ledger-storage-net": Obj{
			"metadata": Meta("ledger-storage-net", WithNS("ledger"), WithoutNonce(), WithGen(1)),
			"spec":     Obj{"config": strings.ReplaceAll(goodNADCfg, "192.168.50.0/24", "192.168.60.0/24")},
		}}), goodLogs, WithTable(goodTable))
	RunCase(t, S, "wrong rangeStart 192.168.50.10 in NAD", 1, []string{"must configure rangeStart 192.168.50.20 and rangeEnd 192.168.50.50"},
		Changed(base, map[string]any{"ledger/net-attach-def/ledger-storage-net": Obj{
			"metadata": Meta("ledger-storage-net", WithNS("ledger"), WithoutNonce(), WithGen(1)),
			"spec":     Obj{"config": strings.ReplaceAll(goodNADCfg, "192.168.50.20", "192.168.50.10")},
		}}), goodLogs, WithTable(goodTable))
	RunCase(t, S, "wrong CNI type bridge in NAD", 1, []string{"must use CNI plugin type ptp"},
		Changed(base, map[string]any{"ledger/net-attach-def/ledger-storage-net": Obj{
			"metadata": Meta("ledger-storage-net", WithNS("ledger"), WithoutNonce(), WithGen(1)),
			"spec":     Obj{"config": strings.ReplaceAll(goodNADCfg, `"ptp"`, `"bridge"`)},
		}}), goodLogs, WithTable(goodTable))
	RunCase(t, S, "extra NAD in ledger", 1, []string{"extra NetworkAttachmentDefinition object(s) present in ledger (bonus-net)"},
		Changed(base, map[string]any{"ledger/net-attach-def/bonus-net": Obj{
			"metadata": Meta("bonus-net", WithNS("ledger"), WithoutNonce(), WithGen(1)),
			"spec":     Obj{"config": goodNADCfg},
		}}), goodLogs, WithTable(goodTable))
	RunCase(t, S, "storage-peer NAD edited", 1, []string{"NetworkAttachmentDefinition storage-peer in ledger was edited"},
		Changed(base, map[string]any{"ledger/net-attach-def/storage-peer": Obj{
			"metadata": Meta("storage-peer", WithNS("ledger"), WithGen(2)),
			"spec":     Obj{"config": goodNADCfg},
		}}), goodLogs, WithTable(goodTable))
	RunCase(t, S, "phoenix-api Deployment edited", 1, []string{"Deployment phoenix-api in ledger was edited"},
		Changed(base, map[string]any{"ledger/deployments/phoenix-api": apiDeploy(true, 3, 1, 1)}),
		goodLogs, WithTable(goodTable))
	RunCase(t, S, "Service phoenix-api modified", 1, []string{"Service phoenix-api in ledger was changed"},
		Changed(base, map[string]any{"ledger/services/phoenix-api": Obj{
			"metadata": Meta("phoenix-api", WithNS("ledger"), WithoutNonce()),
			"spec":     Obj{"type": "NodePort", "selector": map[string]string{"app": "phoenix-api"}, "ports": []Obj{{"port": 8080}}},
		}}), goodLogs, WithTable(goodTable))
	RunCase(t, S, "net1 IP outside range (192.168.50.11)", 1, []string{"net1 does not have an IPv4 address in 192.168.50.20-192.168.50.50/24"},
		base, goodLogs, WithTable(makeTable("", "3: net1 inet 192.168.50.11/24 brd 192.168.50.255 scope global net1", "", "")))
	RunCase(t, S, "live HTTP over net1 fails", 1, []string{"HTTP over net1 from phoenix-web to 192.168.50.10:8080 did not reach phoenix-api"},
		base, goodLogs, WithTable(makeTable("", "", "!1", "")))
	RunCase(t, S, "live HTTP over primary eth0 fails", 1, []string{"HTTP over primary eth0 from phoenix-web to phoenix-api:8080 did not reach phoenix-api"},
		base, goodLogs, WithTable(makeTable("", "", "", "!1")))
	RunCase(t, S, "extra net2 interface in network-status", 1, []string{"has extra interfaces attached beyond eth0 and net1"},
		Changed(base, map[string]any{
			"ledger/pods/" + webPod: podObj(webPod, "phoenix-web", "", "", append(append([]Obj(nil), goodStatus...),
				Obj{"name": "ledger/other", "interface": "net2", "ips": []string{"192.168.60.2"}})),
		}), goodLogs, WithTable(goodTable))
}

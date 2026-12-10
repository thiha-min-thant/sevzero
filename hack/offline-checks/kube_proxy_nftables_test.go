package offlinechecks

import (
	"fmt"
	"strings"
	"testing"
)

func TestKubeProxyNftables(t *testing.T) {
	t.Parallel()

	const (
		S          = "k8s/networking/kube-proxy-nftables"
		kpImage    = "registry.k8s.io/kube-proxy:v1.37.0"
		initPodUID = "11111111-1111-1111-1111-111111111111"
		newPodUID  = "22222222-2222-2222-2222-222222222222"
	)

	kpCmd := []string{"/usr/local/bin/kube-proxy", "--config=/var/lib/kube-proxy/config.conf", "--hostname-override=$(NODE_NAME)"}
	kpSpecStr := kpImage + `|["/usr/local/bin/kube-proxy","--config=/var/lib/kube-proxy/config.conf","--hostname-override=$(NODE_NAME)"]|`
	kpSpecHash := SHA256Hex(Nonce + ":" + kpSpecStr)
	initPodHash := SHA256Hex(Nonce + ":" + initPodUID)

	deploy := func(name string, replicas, generation int, nonce bool) Obj {
		opts := []MetaOpt{WithNS("ledger"), WithGen(generation)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"spec":     Obj{"replicas": replicas},
		}
	}

	svc := func(name, typ string, port, nodePort int, nonce bool, selector map[string]string) Obj {
		p := Obj{"protocol": "TCP", "port": port, "targetPort": port}
		if nodePort != 0 {
			p["nodePort"] = nodePort
		}
		if selector == nil {
			selector = map[string]string{"app": "phoenix-api"}
		}
		opts := []MetaOpt{WithNS("ledger")}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"spec":     Obj{"type": typ, "selector": selector, "ports": []Obj{p}},
		}
	}

	kpCM := func(modeLine string, nonce bool, kubeconfig *string, kindLine string) Obj {
		if modeLine == "" {
			modeLine = "mode: nftables"
		}
		if kindLine == "" {
			kindLine = "kind: KubeProxyConfiguration"
		}
		conf := fmt.Sprintf("apiVersion: kubeproxy.config.k8s.io/v1alpha1\n%s\n%s\n", kindLine, modeLine)
		data := map[string]string{"config.conf": conf}
		if kubeconfig != nil {
			data["kubeconfig.conf"] = *kubeconfig
		}
		opts := []MetaOpt{WithNS("kube-system")}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{"metadata": Meta("kube-proxy", opts...), "data": data}
	}

	defaultKubeconfig := "apiVersion: v1\nkind: Config\n"

	type kpDSOpts struct {
		noNonce bool
		image   string
		cmd     []string
		args    []string
		cmName  string
		desired int
		updated int
		ready   int
		current int
		zeroRdy bool
	}

	kpDS := func(o kpDSOpts) Obj {
		if o.image == "" {
			o.image = kpImage
		}
		cmd := o.cmd
		if cmd == nil {
			cmd = append([]string(nil), kpCmd...)
		}
		if o.cmName == "" {
			o.cmName = "kube-proxy"
		}
		if o.desired == 0 {
			o.desired = 1
		}
		if o.updated == 0 {
			o.updated = 1
		}
		ready := o.ready
		if ready == 0 && !o.zeroRdy {
			ready = 1
		}
		if o.current == 0 {
			o.current = 1
		}
		container := Obj{"name": "kube-proxy", "image": o.image, "command": cmd}
		if o.args != nil {
			container["args"] = o.args
		}
		opts := []MetaOpt{WithNS("kube-system")}
		if o.noNonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta("kube-proxy", opts...),
			"spec": Obj{
				"template": Obj{
					"spec": Obj{
						"containers": []Obj{container},
						"volumes":    []Obj{{"name": "kube-proxy", "configMap": Obj{"name": o.cmName}}},
					},
				},
			},
			"status": Obj{
				"desiredNumberScheduled": o.desired,
				"updatedNumberScheduled": o.updated,
				"numberReady":            ready,
				"currentNumberScheduled": o.current,
			},
		}
	}

	kpPod := func(name, uid, phase string, ready, deleting bool) Obj {
		if name == "" {
			name = "kube-proxy-new11"
		}
		if uid == "" {
			uid = newPodUID
		}
		if phase == "" {
			phase = "Running"
		}
		m := Meta(name, WithNS("kube-system"), WithoutNonce(), WithLabels(map[string]string{"k8s-app": "kube-proxy"}), WithUID(uid))
		if deleting {
			m["deletionTimestamp"] = "2026-12-03T17:00:00Z"
		}
		return Obj{
			"metadata": m,
			"status":   Obj{"phase": phase, "containerStatuses": []Obj{{"name": "kube-proxy", "ready": ready}}},
		}
	}

	solved := Objs{
		"_/namespaces/ledger": {
			"metadata": Meta("ledger", WithoutNonce(), WithAnnotations(map[string]string{
				"ledger.internal/kube-proxy-spec": kpSpecHash,
				"ledger.internal/initial-kp-pod":  initPodHash,
			})),
		},
		"ledger/deployments/phoenix-api":      deploy("phoenix-api", 2, 2, true),
		"ledger/deployments/phoenix-web":      deploy("phoenix-web", 1, 2, true),
		"ledger/services/phoenix-api":         svc("phoenix-api", "ClusterIP", 8080, 0, true, nil),
		"ledger/services/phoenix-api-partner": svc("phoenix-api-partner", "NodePort", 8080, 30080, true, nil),
		"kube-system/configmaps/kube-proxy":   kpCM("", true, &defaultKubeconfig, ""),
		"kube-system/daemonsets/kube-proxy":   kpDS(kpDSOpts{}),
		"kube-system/pods/kube-proxy-new11":   kpPod("", "", "", true, false),
	}

	okWeb := "2026-12-03T17:00:01Z clusterip=ok(phoenix-api-7b8c-a1) nodeport=ok(phoenix-api-7b8c-b2)\n" +
		"2026-12-03T17:00:03Z clusterip=ok(phoenix-api-7b8c-b2) nodeport=ok(phoenix-api-7b8c-a1)\n" +
		"2026-12-03T17:00:05Z clusterip=ok(phoenix-api-7b8c-a1) nodeport=ok(phoenix-api-7b8c-a1)\n"
	okKPLog := "I1203 17:00:00.123 1 server_linux.go:231] \"Using nftables Proxier\"\n"
	okLogs := Logs{
		"ledger/deploy/phoenix-web":    okWeb,
		"kube-system/kube-proxy-new11": okKPLog,
	}
	okNFT := "exec * nft list table ip kube-proxy\t" +
		`table ip kube-proxy {\n` +
		`  elements = { 10.96.2.121 . tcp . 8080 : goto service-AAA-ledger/phoenix-api/tcp/ }\n` +
		`  elements = { 10.96.3.122 . tcp . 8080 : goto service-BBB-ledger/phoenix-api-partner/tcp/ }\n` +
		`  elements = { tcp . 30080 : goto external-BBB-ledger/phoenix-api-partner/tcp/ }\n` +
		`}\n` + "\n"

	RunCase(t, S, "the reference solution", 0, []string{"PASS: kube-proxy runs in nftables mode"}, solved, okLogs, WithTable(okNFT))

	RunCase(t, S, `quoted mode: "nftables" in config.conf`, 0, []string{"PASS:"},
		Changed(solved, map[string]any{"kube-system/configmaps/kube-proxy": kpCM(`mode: "nftables"`, true, &defaultKubeconfig, "")}),
		okLogs, WithTable(okNFT))

	startObjs := Changed(solved, map[string]any{
		"kube-system/configmaps/kube-proxy": kpCM("mode: iptables", true, &defaultKubeconfig, ""),
		"kube-system/pods/kube-proxy-new11": nil,
		"kube-system/pods/kube-proxy-old00": kpPod("kube-proxy-old00", initPodUID, "Running", true, false),
	})
	startLogs := Logs{
		"ledger/deploy/phoenix-web":    okWeb,
		"kube-system/kube-proxy-old00": "I1203 16:50:00.123 1 server_linux.go:144] \"Using iptables Proxier\"\n",
	}
	RunCase(t, S, "the start state (iptables mode)", 1, []string{"has mode 'iptables'; set mode to nftables"},
		startObjs, startLogs, WithTable("exec * nft list table ip kube-proxy\t!1\n"))

	RunCase(t, S, "ConfigMap edited to nftables without restarting kube-proxy pod", 1,
		[]string{"still the original pod from before the change; restart DaemonSet kube-proxy"},
		Changed(solved, map[string]any{
			"kube-system/pods/kube-proxy-new11": nil,
			"kube-system/pods/kube-proxy-old00": kpPod("kube-proxy-old00", initPodUID, "Running", true, false),
		}), startLogs, WithTable("exec * nft list table ip kube-proxy\t!1\n"))

	RunCase(t, S, "mode set to ipvs instead of nftables", 1, []string{"has mode 'ipvs'; set mode to nftables"},
		Changed(solved, map[string]any{"kube-system/configmaps/kube-proxy": kpCM("mode: ipvs", true, &defaultKubeconfig, "")}),
		okLogs, WithTable(okNFT))

	RunCase(t, S, "duplicate mode lines in config.conf", 1, []string{"has 2 mode: entries"},
		Changed(solved, map[string]any{"kube-system/configmaps/kube-proxy": kpCM("mode: iptables\nmode: nftables", true, &defaultKubeconfig, "")}),
		okLogs, WithTable(okNFT))

	RunCase(t, S, "ConfigMap kube-proxy recreated without nonce", 1, []string{"ConfigMap kube-proxy in kube-system was recreated"},
		Changed(solved, map[string]any{"kube-system/configmaps/kube-proxy": kpCM("", false, &defaultKubeconfig, "")}),
		okLogs, WithTable(okNFT))

	RunCase(t, S, "ConfigMap kube-proxy missing kubeconfig.conf", 1, []string{`missing data["kubeconfig.conf"]`},
		Changed(solved, map[string]any{"kube-system/configmaps/kube-proxy": kpCM("", true, nil, "")}),
		okLogs, WithTable(okNFT))

	RunCase(t, S, "DaemonSet kube-proxy given --proxy-mode=nftables CLI flag", 1, []string{"image, command, or args were changed"},
		Changed(solved, map[string]any{"kube-system/daemonsets/kube-proxy": kpDS(kpDSOpts{cmd: append(append([]string(nil), kpCmd...), "--proxy-mode=nftables")})}),
		okLogs, WithTable(okNFT))

	RunCase(t, S, "DaemonSet kube-proxy mounts different ConfigMap", 1, []string{"no longer mounts ConfigMap kube-proxy"},
		Changed(solved, map[string]any{"kube-system/daemonsets/kube-proxy": kpDS(kpDSOpts{cmName: "custom-proxy"})}),
		okLogs, WithTable(okNFT))

	RunCase(t, S, "DaemonSet kube-proxy not ready", 1, []string{"not fully rolled out and Ready"},
		Changed(solved, map[string]any{"kube-system/daemonsets/kube-proxy": kpDS(kpDSOpts{zeroRdy: true})}),
		okLogs, WithTable(okNFT))

	RunCase(t, S, "new pod logs still show iptables proxier", 1, []string{"still started with the iptables proxier"},
		solved, Logs{
			"ledger/deploy/phoenix-web":    okWeb,
			"kube-system/kube-proxy-new11": "I1203 17:00:00.123 1 server_linux.go:144] \"Using iptables Proxier\"\n",
		}, WithTable(okNFT))

	RunCase(t, S, "nftables table ip kube-proxy missing Services", 1,
		[]string{"nftables table ip kube-proxy in kube-proxy-new11 does not contain live rules"},
		solved, okLogs, WithTable("exec * nft list table ip kube-proxy\t!1\n"))

	RunCase(t, S, "phoenix-web NodePort probes failing", 1,
		[]string{"did not all succeed on both ClusterIP and NodePort 30080"},
		solved, Logs{
			"ledger/deploy/phoenix-web":    strings.Repeat("2026-12-03T17:00:01Z clusterip=ok(phoenix-api-7b8c-a1) nodeport=fail(000)\n", 3),
			"kube-system/kube-proxy-new11": okKPLog,
		}, WithTable(okNFT))

	RunCase(t, S, "phoenix-api Deployment edited", 1, []string{"Deployment phoenix-api in ledger was edited"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-api": deploy("phoenix-api", 2, 3, true)}),
		okLogs, WithTable(okNFT))

	RunCase(t, S, "Service phoenix-api-partner changed", 1, []string{"Service phoenix-api-partner in ledger was changed"},
		Changed(solved, map[string]any{"ledger/services/phoenix-api-partner": svc("phoenix-api-partner", "NodePort", 8080, 30081, true, nil)}),
		okLogs, WithTable(okNFT))

	RunCase(t, S, "baseline kube-proxy-spec annotation stripped from namespace ledger (fail closed)", 1,
		[]string{"missing its kube-proxy baseline annotation (ledger.internal/kube-proxy-spec)"},
		Changed(solved, map[string]any{
			"_/namespaces/ledger": Obj{
				"metadata": Meta("ledger", WithoutNonce(), WithAnnotations(map[string]string{"ledger.internal/initial-kp-pod": initPodHash})),
			},
			"kube-system/daemonsets/kube-proxy": kpDS(kpDSOpts{cmd: append(append([]string(nil), kpCmd...), "--proxy-mode=nftables")}),
		}), okLogs, WithTable(okNFT))

	RunCase(t, S, "baseline initial-kp-pod annotation stripped from namespace ledger (fail closed)", 1,
		[]string{"missing its kube-proxy baseline annotation (ledger.internal/initial-kp-pod)"},
		Changed(solved, map[string]any{
			"_/namespaces/ledger": Obj{
				"metadata": Meta("ledger", WithoutNonce(), WithAnnotations(map[string]string{"ledger.internal/kube-proxy-spec": kpSpecHash})),
			},
		}), okLogs, WithTable(okNFT))
}

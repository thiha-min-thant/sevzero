package offlinechecks

import (
	"strings"
	"testing"
)

func TestWireguardBetweenNodes(t *testing.T) {
	t.Parallel()

	const (
		S     = "k8s/networking/wireguard-between-nodes"
		cp    = "sev-test-control-plane"
		w1    = "sev-test-worker"
		w2    = "sev-test-worker2"
		cpPod = "cilium-cp001"
		w1Pod = "cilium-w1001"
		w2Pod = "cilium-w2001"

		wgOK = "Encryption: Wireguard                 \\n" +
			"Interface: cilium_wg0\\n" +
			"\\tPublic key: SFTHaURyymAh61yY+89Bumx4Yl7Ek0HYm2mSxyE/ozQ=\\n" +
			"\\tNumber of peers: 2\\n"
		wgOnePeer = "Encryption: Wireguard                 \\n" +
			"Interface: cilium_wg0\\n" +
			"\\tPublic key: SFTHaURyymAh61yY+89Bumx4Yl7Ek0HYm2mSxyE/ozQ=\\n" +
			"\\tNumber of peers: 1\\n"
		encDisabled = "Encryption: Disabled                  \\n"
		encIPsec    = "Encryption: IPsec                     \\n"

		stWorkerEn  = "Encryption:              Wireguard       [NodeEncryption: Enabled, cilium_wg0 (Port: 51871, Peers: 2)]\\n"
		stWorkerDis = "Encryption:              Wireguard       [NodeEncryption: Disabled, cilium_wg0 (Port: 51871, Peers: 2)]\\n"
		stCPOpt     = "Encryption:              Wireguard       [NodeEncryption: OptedOut, cilium_wg0 (Port: 51871, Peers: 2)]\\n"
		stCPEn      = "Encryption:              Wireguard       [NodeEncryption: Enabled, cilium_wg0 (Port: 51871, Peers: 2)]\\n"
		stCPDis     = "Encryption:              Wireguard       [NodeEncryption: Disabled, cilium_wg0 (Port: 51871, Peers: 2)]\\n"
	)

	h := func(name string) string {
		return SHA256Hex(Nonce + ":" + name)
	}
	intPtr := func(n int) *int { return &n }

	node := func(name string) Obj {
		return Obj{"metadata": Meta(name, WithoutNonce())}
	}

	type deployOpts struct {
		ns         string
		generation int
		replicas   int
		avail      *int
		noNonce    bool
	}
	deploy := func(name string, o deployOpts) Obj {
		ns := o.ns
		if ns == "" {
			ns = "ledger"
		}
		gen := o.generation
		if gen == 0 {
			gen = 2
		}
		replicas := o.replicas
		if replicas == 0 {
			replicas = 1
		}
		avail := 1
		if o.avail != nil {
			avail = *o.avail
		}
		opts := []MetaOpt{WithNS(ns), WithGen(gen)}
		if o.noNonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"availableReplicas": avail},
		}
	}

	pod := func(name, ns, app, nodeName, labelKey string) Obj {
		if labelKey == "" {
			labelKey = "app"
		}
		return Obj{
			"metadata": Meta(name, WithNS(ns), WithoutNonce(), WithLabels(map[string]string{labelKey: app})),
			"spec":     Obj{"nodeName": nodeName},
		}
	}

	svc := func(port int) Obj {
		if port == 0 {
			port = 8080
		}
		return Obj{
			"metadata": Meta("phoenix-api", WithNS("ledger")),
			"spec": Obj{
				"type":     "ClusterIP",
				"selector": map[string]string{"app": "phoenix-api"},
				"ports":    []Obj{{"port": port, "targetPort": 8080}},
			},
		}
	}

	ds := func(ready, updated, desired int) Obj {
		return Obj{
			"metadata": Meta("cilium", WithNS("kube-system"), WithoutNonce()),
			"status": Obj{
				"numberReady":            ready,
				"updatedNumberScheduled": updated,
				"desiredNumberScheduled": desired,
			},
		}
	}

	cm := func(data map[string]string) Obj {
		return Obj{"metadata": Meta("cilium-config", WithNS("kube-system"), WithoutNonce()), "data": data}
	}

	type tableOpts struct {
		cpEnc string
		w1Enc string
		w2Enc string
		cpSt  string
		w1St  string
		w2St  string
		tx1   string
		tx2   string
		rx1   string
		rx2   string
	}
	makeTable := func(o tableOpts) string {
		if o.cpEnc == "" {
			o.cpEnc = wgOK
		}
		if o.w1Enc == "" {
			o.w1Enc = wgOK
		}
		if o.w2Enc == "" {
			o.w2Enc = wgOK
		}
		if o.cpSt == "" {
			o.cpSt = stCPOpt
		}
		if o.w1St == "" {
			o.w1St = stWorkerEn
		}
		if o.w2St == "" {
			o.w2St = stWorkerEn
		}
		if o.tx1 == "" {
			o.tx1 = "100"
		}
		if o.tx2 == "" {
			o.tx2 = "124"
		}
		if o.rx1 == "" {
			o.rx1 = "80"
		}
		if o.rx2 == "" {
			o.rx2 = "105"
		}
		rows := []string{
			"*exec " + cpPod + "*cilium-dbg encrypt status*\t" + o.cpEnc,
			"*exec " + w1Pod + "*cilium-dbg encrypt status*\t" + o.w1Enc,
			"*exec " + w2Pod + "*cilium-dbg encrypt status*\t" + o.w2Enc,
			"*exec " + cpPod + "*cilium-dbg status*\t" + o.cpSt,
			"*exec " + w1Pod + "*cilium-dbg status*\t" + o.w1St,
			"*exec " + w2Pod + "*cilium-dbg status*\t" + o.w2St,
			"*exec " + w1Pod + "*pass1*tx_packets*\t" + o.tx1,
			"*exec " + w1Pod + "*pass2*tx_packets*\t" + o.tx2,
			"*exec " + w2Pod + "*pass1*rx_packets*\t" + o.rx1,
			"*exec " + w2Pod + "*pass2*rx_packets*\t" + o.rx2,
		}
		return strings.Join(rows, "\n") + "\n"
	}

	solved := Objs{
		"_/namespaces/ledger": {
			"metadata": Meta("ledger", WithAnnotations(map[string]string{
				"ledger.internal/cp-node":  h(cp),
				"ledger.internal/web-node": h(w1),
				"ledger.internal/api-node": h(w2),
			})),
		},
		"_/nodes/" + cp:                           node(cp),
		"_/nodes/" + w1:                           node(w1),
		"_/nodes/" + w2:                           node(w2),
		"ledger/deployments/phoenix-api":          deploy("phoenix-api", deployOpts{}),
		"ledger/deployments/phoenix-web":          deploy("phoenix-web", deployOpts{}),
		"ledger/services/phoenix-api":             svc(8080),
		"ledger/pods/phoenix-web-a":               pod("phoenix-web-a", "ledger", "phoenix-web", w1, "app"),
		"ledger/pods/phoenix-api-a":               pod("phoenix-api-a", "ledger", "phoenix-api", w2, "app"),
		"kube-system/pods/" + cpPod:               pod(cpPod, "kube-system", "cilium", cp, "k8s-app"),
		"kube-system/pods/" + w1Pod:               pod(w1Pod, "kube-system", "cilium", w1, "k8s-app"),
		"kube-system/pods/" + w2Pod:               pod(w2Pod, "kube-system", "cilium", w2, "k8s-app"),
		"kube-system/daemonsets/cilium":           ds(3, 3, 3),
		"kube-system/deployments/cilium-operator": deploy("cilium-operator", deployOpts{ns: "kube-system", noNonce: true}),
		"kube-system/configmaps/cilium-config": cm(map[string]string{
			"enable-wireguard": "true",
			"encrypt-node":     "true",
			"enable-hubble":    "true",
			"ipam":             "kubernetes",
			"routing-mode":     "tunnel",
		}),
	}

	okLogs := Logs{
		"ledger/deploy/phoenix-web": "2026-12-03T16:00:00Z api=ok(phoenix-api-7455db4b5-abcde)\n" +
			"2026-12-03T16:00:02Z api=ok(phoenix-api-7455db4b5-abcde)\n",
	}
	failLogs := Logs{
		"ledger/deploy/phoenix-web": "2026-12-03T16:00:00Z api=unreachable\n" +
			"2026-12-03T16:00:02Z api=unreachable\n",
	}

	tbl := makeTable(tableOpts{})

	RunCase(t, S, "the reference solution (control-plane OptedOut, workers Enabled)", 0,
		[]string{"PASS: Cilium WireGuard and node-to-node encryption are active on cilium_wg0"},
		solved, okLogs, WithTable(tbl))

	RunCase(t, S, "control-plane NodeEncryption Enabled also accepted", 0,
		[]string{"PASS: Cilium WireGuard and node-to-node encryption are active"},
		solved, okLogs, WithTable(makeTable(tableOpts{cpSt: stCPEn})))

	RunCase(t, S, "start state (encryption disabled)", 1, []string{
		`must set enable-wireguard to "true"`,
		`must set encrypt-node to "true"`,
		"still reports Encryption: Disabled",
	}, Changed(solved, map[string]any{
		"kube-system/configmaps/cilium-config": cm(map[string]string{
			"enable-hubble": "true", "ipam": "kubernetes", "routing-mode": "tunnel",
		}),
	}), okLogs, WithTable(makeTable(tableOpts{cpEnc: encDisabled, w1Enc: encDisabled, w2Enc: encDisabled})))

	RunCase(t, S, "cilium-config patched without rolling ds/cilium", 1,
		[]string{"still reports Encryption: Disabled; roll DaemonSet cilium"},
		solved, okLogs, WithTable(makeTable(tableOpts{cpEnc: encDisabled, w1Enc: encDisabled, w2Enc: encDisabled})))

	RunCase(t, S, "enable-wireguard only without encrypt-node", 1, []string{
		`must set encrypt-node to "true"`,
		"does not have node-to-node encryption active",
	}, Changed(solved, map[string]any{
		"kube-system/configmaps/cilium-config": cm(map[string]string{
			"enable-wireguard": "true",
			"enable-hubble":    "true",
			"ipam":             "kubernetes",
			"routing-mode":     "tunnel",
		}),
	}), okLogs, WithTable(makeTable(tableOpts{cpSt: stCPDis, w1St: stWorkerDis, w2St: stWorkerDis})))

	RunCase(t, S, "encrypt-node set in ConfigMap but ds/cilium not rolled yet", 1,
		[]string{"does not have node-to-node encryption active"},
		solved, okLogs, WithTable(makeTable(tableOpts{cpSt: stCPDis, w1St: stWorkerDis, w2St: stWorkerDis})))

	RunCase(t, S, "IPsec enabled instead of WireGuard", 1, []string{
		"enables IPsec (enable-ipsec=true)",
		"reports Encryption: IPsec; expected Wireguard",
	}, Changed(solved, map[string]any{
		"kube-system/configmaps/cilium-config": cm(map[string]string{
			"enable-ipsec":  "true",
			"enable-hubble": "true",
			"ipam":          "kubernetes",
			"routing-mode":  "tunnel",
		}),
	}), okLogs, WithTable(makeTable(tableOpts{cpEnc: encIPsec, w1Enc: encIPsec, w2Enc: encIPsec})))

	RunCase(t, S, "zTunnel enabled instead of WireGuard", 1,
		[]string{"enables zTunnel (enable-ztunnel=true)"},
		Changed(solved, map[string]any{
			"kube-system/configmaps/cilium-config": cm(map[string]string{
				"enable-wireguard": "true",
				"encrypt-node":     "true",
				"enable-ztunnel":   "true",
				"enable-hubble":    "true",
				"ipam":             "kubernetes",
				"routing-mode":     "tunnel",
			}),
		}), okLogs, WithTable(tbl))

	RunCase(t, S, "incomplete WireGuard peering (only 1 peer)", 1,
		[]string{"has 1 WireGuard peer(s); expected at least 2"},
		solved, okLogs, WithTable(makeTable(tableOpts{w1Enc: wgOnePeer})))

	RunCase(t, S, "cilium_wg0 counters frozen (traffic not traversing WireGuard)", 1,
		[]string{"cilium_wg0 packet counters did not advance across nodes"},
		solved, okLogs, WithTable(makeTable(tableOpts{tx1: "100", tx2: "100", rx1: "80", rx2: "80"})))

	RunCase(t, S, "phoenix-web moved onto phoenix-api's worker node", 1,
		[]string{"pod app=phoenix-web in ledger must stay running on " + w1},
		Changed(solved, map[string]any{"ledger/pods/phoenix-web-a": pod("phoenix-web-a", "ledger", "phoenix-web", w2, "app")}),
		okLogs, WithTable(tbl))

	RunCase(t, S, "phoenix-web Deployment edited", 1,
		[]string{"Deployment phoenix-web in ledger was edited"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-web": deploy("phoenix-web", deployOpts{generation: 3})}),
		okLogs, WithTable(tbl))

	RunCase(t, S, "phoenix-api Deployment edited", 1,
		[]string{"Deployment phoenix-api in ledger was edited"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-api": deploy("phoenix-api", deployOpts{generation: 3})}),
		okLogs, WithTable(tbl))

	RunCase(t, S, "Service phoenix-api modified", 1,
		[]string{"Service phoenix-api in ledger was changed or recreated"},
		Changed(solved, map[string]any{"ledger/services/phoenix-api": svc(9090)}),
		okLogs, WithTable(tbl))

	RunCase(t, S, "phoenix-web cross-node traffic failing", 1,
		[]string{"is not receiving healthy cross-node answers from phoenix-api"},
		solved, failLogs, WithTable(tbl))

	RunCase(t, S, "ds/cilium rollout incomplete (2/3 ready)", 1,
		[]string{"DaemonSet cilium in kube-system is not fully rolled out and ready"},
		Changed(solved, map[string]any{"kube-system/daemonsets/cilium": ds(2, 2, 3)}),
		okLogs, WithTable(tbl))

	RunCase(t, S, "cilium-operator unavailable", 1,
		[]string{"Deployment cilium-operator in kube-system has 0 available replicas"},
		Changed(solved, map[string]any{"kube-system/deployments/cilium-operator": deploy("cilium-operator", deployOpts{ns: "kube-system", avail: intPtr(0), noNonce: true})}),
		okLogs, WithTable(tbl))

	RunCase(t, S, "existing cilium-config settings altered (Hubble disabled)", 1,
		[]string{"altered existing CNI settings"},
		Changed(solved, map[string]any{
			"kube-system/configmaps/cilium-config": cm(map[string]string{
				"enable-wireguard": "true",
				"encrypt-node":     "true",
				"enable-hubble":    "false",
				"ipam":             "kubernetes",
				"routing-mode":     "tunnel",
			}),
		}), okLogs, WithTable(tbl))

	RunCase(t, S, "namespace ledger recreated without nonce", 1,
		[]string{"namespace ledger or the cluster nodes are not the ones that were deployed"},
		Changed(solved, map[string]any{"_/namespaces/ledger": Obj{"metadata": Meta("ledger", WithoutNonce())}}),
		okLogs, WithTable(tbl))
}

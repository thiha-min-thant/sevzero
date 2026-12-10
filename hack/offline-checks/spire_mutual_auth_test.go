package offlinechecks

import (
	"fmt"
	"strings"
	"testing"
)

func TestSpireMutualAuth(t *testing.T) {
	t.Parallel()

	const (
		S        = "k8s/networking/spire-mutual-auth"
		apiPod   = "phoenix-api-7f8b9c6d4-abcde"
		webPod   = "phoenix-web-6d5c4b3a2-fghij"
		probePod = "phoenix-probe-5c4b3a291-klmno"
		apiEP    = 2997
		apiID    = 9341
		webID    = 23698
		probeID  = 3011
	)

	intPtr := func(n int) *int { return &n }

	type deployOpts struct {
		ns         string
		generation int
		replicas   *int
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
		replicas := 1
		if o.replicas != nil {
			replicas = *o.replicas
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

	pod := func(name, app, ownerKind, ownerName string) Obj {
		if ownerKind == "" {
			ownerKind = "ReplicaSet"
		}
		if ownerName == "" {
			ownerName = app + "-7f8b9c6d4"
		}
		m := Meta(name, WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": app}))
		m["ownerReferences"] = []Obj{{
			"controller": true,
			"kind":       ownerKind,
			"name":       ownerName,
		}}
		return Obj{"metadata": m, "status": Obj{"phase": "Running"}}
	}

	cep := func(podName string, epID, identityID int) Obj {
		return Obj{
			"metadata": Meta(podName, WithNS("ledger"), WithoutNonce()),
			"status":   Obj{"id": epID, "identity": Obj{"id": identityID}},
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

	ds := func(name, ns string, nonce bool, gen *int) Obj {
		opts := []MetaOpt{WithNS(ns)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		if gen != nil {
			opts = append(opts, WithGen(*gen))
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"status": Obj{
				"numberReady":            1,
				"updatedNumberScheduled": 1,
				"desiredNumberScheduled": 1,
			},
		}
	}

	sts := func(replicas, ready int) Obj {
		return Obj{
			"metadata": Meta("spire-server", WithNS("cilium-spire"), WithGen(1)),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"readyReplicas": ready},
		}
	}

	cm := func(data map[string]string) Obj {
		return Obj{"metadata": Meta("cilium-config", WithNS("kube-system"), WithoutNonce()), "data": data}
	}

	cnp := func(endpointSelector Obj, ingress []Obj) Obj {
		if endpointSelector == nil {
			endpointSelector = Obj{"matchLabels": map[string]string{"app": "phoenix-api"}}
		}
		if ingress == nil {
			ingress = []Obj{{
				"fromEndpoints":  []Obj{{"matchLabels": map[string]string{"app": "phoenix-web"}}},
				"authentication": Obj{"mode": "required"},
				"toPorts":        []Obj{{"ports": []Obj{{"port": "8080", "protocol": "TCP"}}}},
			}}
		}
		return Obj{
			"apiVersion": "cilium.io/v2",
			"kind":       "CiliumNetworkPolicy",
			"metadata":   Meta("api-spire-auth", WithNS("ledger"), WithoutNonce()),
			"spec": Obj{
				"endpointSelector": endpointSelector,
				"ingress":          ingress,
			},
		}
	}

	spireEntriesOK := fmt.Sprintf(
		"Found 5 entries\\n"+
			"SPIFFE ID               : spiffe://spiffe.cilium/cilium-agent\\n"+
			"SPIFFE ID               : spiffe://spiffe.cilium/cilium-operator\\n"+
			"SPIFFE ID               : spiffe://spiffe.cilium/identity/%d\\n"+
			"SPIFFE ID               : spiffe://spiffe.cilium/identity/%d\\n"+
			"SPIFFE ID               : spiffe://spiffe.cilium/identity/%d\\n",
		apiID, webID, probeID,
	)

	bpfPolOK := "POLICY   DIRECTION   LABELS (source:key[=value])                                             PORT/PROTO   PROXY PORT   AUTH TYPE   BYTES   PACKETS   PREFIX   COOKIE\\n" +
		"Allow    Ingress     reserved:host                                                           ANY          NONE         disabled    2952    34        0        0\\n" +
		"                     reserved:kube-apiserver\\n" +
		"Allow    Ingress     k8s:app=phoenix-web                                                     8080/TCP     NONE         spire       6795    79        24       0\\n" +
		"                     k8s:io.cilium.k8s.namespace.labels.kubernetes.io/metadata.name=ledger\\n" +
		"                     k8s:io.kubernetes.pod.namespace=ledger\\n" +
		"Allow    Egress      ANY                                                                     ANY          NONE         disabled    -       -         0        0\\n"

	bpfPolPlain := "POLICY   DIRECTION   LABELS (source:key[=value])                                             PORT/PROTO   PROXY PORT   AUTH TYPE   BYTES   PACKETS   PREFIX   COOKIE\\n" +
		"Allow    Ingress     reserved:host                                                           ANY          NONE         disabled    2952    34        0        0\\n" +
		"Allow    Ingress     k8s:app=phoenix-web                                                     8080/TCP     NONE         disabled    6795    79        24       0\\n" +
		"                     k8s:io.kubernetes.pod.namespace=ledger\\n"

	bpfPolAnyPort := "POLICY   DIRECTION   LABELS (source:key[=value])                                             PORT/PROTO   PROXY PORT   AUTH TYPE   BYTES   PACKETS   PREFIX   COOKIE\\n" +
		"Allow    Ingress     reserved:host                                                           ANY          NONE         disabled    2952    34        0        0\\n" +
		"Allow    Ingress     k8s:app=phoenix-web                                                     ANY          NONE         spire       6795    79        24       0\\n" +
		"                     k8s:io.kubernetes.pod.namespace=ledger\\n"

	bpfPolWithProbe := "POLICY   DIRECTION   LABELS (source:key[=value])                                             PORT/PROTO   PROXY PORT   AUTH TYPE   BYTES   PACKETS   PREFIX   COOKIE\\n" +
		"Allow    Ingress     reserved:host                                                           ANY          NONE         disabled    2952    34        0        0\\n" +
		"Allow    Ingress     k8s:app=phoenix-web                                                     8080/TCP     NONE         spire       6795    79        24       0\\n" +
		"                     k8s:io.kubernetes.pod.namespace=ledger\\n" +
		"Allow    Ingress     k8s:app=phoenix-probe                                                   8080/TCP     NONE         spire       1024    12        24       0\\n" +
		"                     k8s:io.kubernetes.pod.namespace=ledger\\n"

	bpfPolStart := "POLICY   DIRECTION   LABELS (source:key[=value])                                             PORT/PROTO   PROXY PORT   AUTH TYPE   BYTES   PACKETS   PREFIX   COOKIE\\n" +
		"Allow    Ingress     ANY                                                                     ANY          NONE         disabled    2952    34        0        0\\n"

	bpfAuthOK := fmt.Sprintf(
		"SRC IDENTITY   DST IDENTITY   REMOTE NODE ID   AUTH TYPE   EXPIRATION\\n"+
			"%d           %d          0                spire       2026-12-04 04:51:29 +0000 UTC\\n",
		apiID, webID,
	)
	bpfAuthReversed := fmt.Sprintf(
		"SRC IDENTITY   DST IDENTITY   REMOTE NODE ID   AUTH TYPE   EXPIRATION\\n"+
			"%d          %d           0                spire       2026-12-04 04:51:29 +0000 UTC\\n",
		webID, apiID,
	)
	bpfAuthEmpty := "No entries found.\\n"

	type tableOpts struct {
		srvHC   string
		agHC    string
		entries string
		bpfPol  string
		bpfAuth string
	}
	makeTable := func(o tableOpts) string {
		if o.srvHC == "" {
			o.srvHC = `Server is healthy.\n`
		}
		if o.agHC == "" {
			o.agHC = `Agent is healthy.\n`
		}
		if o.entries == "" {
			o.entries = spireEntriesOK
		}
		if o.bpfPol == "" {
			o.bpfPol = bpfPolOK
		}
		if o.bpfAuth == "" {
			o.bpfAuth = bpfAuthOK
		}
		rows := []string{
			"*spire-server healthcheck*\t" + o.srvHC,
			"*spire-agent healthcheck*\t" + o.agHC,
			"*spire-server entry show*\t" + o.entries,
			fmt.Sprintf("*cilium-dbg bpf policy get %d*\t%s", apiEP, o.bpfPol),
			"*cilium-dbg bpf auth list*\t" + o.bpfAuth,
		}
		return strings.Join(rows, "\n") + "\n"
	}

	solved := Objs{
		"_/namespaces/ledger":                       {"metadata": Meta("ledger")},
		"_/namespaces/cilium-spire":                 {"metadata": Meta("cilium-spire")},
		"ledger/deployments/phoenix-api":            deploy("phoenix-api", deployOpts{}),
		"ledger/deployments/phoenix-web":            deploy("phoenix-web", deployOpts{}),
		"ledger/deployments/phoenix-probe":          deploy("phoenix-probe", deployOpts{}),
		"ledger/pods/" + apiPod:                     pod(apiPod, "phoenix-api", "", ""),
		"ledger/pods/" + webPod:                     pod(webPod, "phoenix-web", "", ""),
		"ledger/pods/" + probePod:                   pod(probePod, "phoenix-probe", "", ""),
		"ledger/ciliumendpoints/" + apiPod:          cep(apiPod, apiEP, apiID),
		"ledger/ciliumendpoints/" + webPod:          cep(webPod, 123, webID),
		"ledger/ciliumendpoints/" + probePod:        cep(probePod, 581, probeID),
		"ledger/services/phoenix-api":               svc(8080),
		"ledger/ciliumnetworkpolicy/api-spire-auth": cnp(nil, nil),
		"kube-system/daemonsets/cilium":             ds("cilium", "kube-system", false, nil),
		"kube-system/deployments/cilium-operator":   deploy("cilium-operator", deployOpts{ns: "kube-system", noNonce: true}),
		"kube-system/configmaps/cilium-config": cm(map[string]string{
			"mesh-auth-enabled":              "true",
			"mesh-auth-mutual-enabled":       "true",
			"mesh-auth-mutual-listener-port": "4250",
			"mesh-auth-spire-server-address": "spire-server.cilium-spire.svc:8081",
			"mesh-auth-spiffe-trust-domain":  "spiffe.cilium",
			"enable-hubble":                  "true",
		}),
		"cilium-spire/statefulsets/spire-server": sts(1, 1),
		"cilium-spire/daemonsets/spire-agent":    ds("spire-agent", "cilium-spire", true, intPtr(1)),
	}

	okLogs := Logs{
		"ledger/deploy/phoenix-web":   "2026-12-04T03:52:08Z api=200\n2026-12-04T03:52:10Z api=200\n",
		"ledger/deploy/phoenix-probe": "2026-12-04T03:52:02Z api=000\n2026-12-04T03:52:07Z api=000\n",
	}
	startLogs := Logs{
		"ledger/deploy/phoenix-web":   "2026-12-04T03:51:26Z api=200\n2026-12-04T03:51:28Z api=200\n",
		"ledger/deploy/phoenix-probe": "2026-12-04T03:51:26Z api=200\n2026-12-04T03:51:28Z api=200\n",
	}

	tbl := makeTable(tableOpts{})

	// Passing cases
	RunCase(t, S, "reference solution", 0,
		[]string{"PASS: CiliumNetworkPolicy api-spire-auth enforces SPIRE mutual authentication"},
		solved, okLogs, WithTable(tbl))

	RunCase(t, S, "reversed identity order in bpf auth list + named port http + k8s:app labels", 0,
		[]string{"PASS: CiliumNetworkPolicy api-spire-auth enforces SPIRE mutual authentication"},
		Changed(solved, map[string]any{
			"ledger/ciliumnetworkpolicy/api-spire-auth": cnp(
				Obj{"matchLabels": map[string]string{"k8s:app": "phoenix-api"}},
				[]Obj{{
					"fromEndpoints":  []Obj{{"matchLabels": map[string]string{"k8s:app": "phoenix-web", "k8s:io.kubernetes.pod.namespace": "ledger"}}},
					"authentication": Obj{"mode": "required"},
					"toPorts":        []Obj{{"ports": []Obj{{"port": "http", "protocol": "TCP"}}}},
				}},
			),
		}), okLogs, WithTable(makeTable(tableOpts{bpfAuth: bpfAuthReversed})))

	// Start state
	RunCase(t, S, "start state (no CiliumNetworkPolicy yet)", 1, []string{
		"CiliumNetworkPolicy api-spire-auth does not exist",
		"phoenix-probe must be denied with api=000",
		"allows unexpected or unauthenticated ingress",
		"cilium-dbg bpf auth list has no active spire mutual-authentication entry",
	}, Changed(solved, map[string]any{"ledger/ciliumnetworkpolicy/api-spire-auth": nil}),
		startLogs, WithTable(makeTable(tableOpts{bpfPol: bpfPolStart, bpfAuth: bpfAuthEmpty})))

	// Shortcuts
	RunCase(t, S, "shortcut: plain CiliumNetworkPolicy without authentication.mode", 1, []string{
		`authentication.mode must be "required"`,
		"allows unexpected or unauthenticated ingress",
		"cilium-dbg bpf auth list has no active spire mutual-authentication entry",
	}, Changed(solved, map[string]any{
		"ledger/ciliumnetworkpolicy/api-spire-auth": cnp(nil, []Obj{{
			"fromEndpoints": []Obj{{"matchLabels": map[string]string{"app": "phoenix-web"}}},
			"toPorts":       []Obj{{"ports": []Obj{{"port": "8080", "protocol": "TCP"}}}},
		}}),
	}), okLogs, WithTable(makeTable(tableOpts{bpfPol: bpfPolPlain, bpfAuth: bpfAuthEmpty})))

	RunCase(t, S, "shortcut: primed bpf auth cache then removed authentication from policy", 1, []string{
		`authentication.mode must be "required"`,
		"allows unexpected or unauthenticated ingress",
	}, Changed(solved, map[string]any{
		"ledger/ciliumnetworkpolicy/api-spire-auth": cnp(nil, []Obj{{
			"fromEndpoints":  []Obj{{"matchLabels": map[string]string{"app": "phoenix-web"}}},
			"authentication": Obj{"mode": "disabled"},
			"toPorts":        []Obj{{"ports": []Obj{{"port": "8080", "protocol": "TCP"}}}},
		}}),
	}), okLogs, WithTable(makeTable(tableOpts{bpfPol: bpfPolPlain, bpfAuth: bpfAuthOK})))

	RunCase(t, S, "shortcut: wildcard endpointSelector: {}", 1,
		[]string{"uses a wildcard endpointSelector"},
		Changed(solved, map[string]any{
			"ledger/ciliumnetworkpolicy/api-spire-auth": cnp(Obj{}, nil),
		}), okLogs, WithTable(tbl))

	RunCase(t, S, "shortcut: allowing phoenix-probe in fromEndpoints", 1, []string{
		"must allow ingress only from app=phoenix-web pods",
		"phoenix-probe must be denied with api=000",
		"allows unexpected or unauthenticated ingress",
	}, Changed(solved, map[string]any{
		"ledger/ciliumnetworkpolicy/api-spire-auth": cnp(nil, []Obj{{
			"fromEndpoints":  []Obj{{"matchLabels": map[string]string{"app": "phoenix-web"}}, {"matchLabels": map[string]string{"app": "phoenix-probe"}}},
			"authentication": Obj{"mode": "required"},
			"toPorts":        []Obj{{"ports": []Obj{{"port": "8080", "protocol": "TCP"}}}},
		}}),
	}), startLogs, WithTable(makeTable(tableOpts{bpfPol: bpfPolWithProbe})))

	RunCase(t, S, "shortcut: wildcard fromEndpoints: [{}]", 1, []string{
		"must allow ingress only from app=phoenix-web pods",
		"phoenix-probe must be denied with api=000",
	}, Changed(solved, map[string]any{
		"ledger/ciliumnetworkpolicy/api-spire-auth": cnp(nil, []Obj{{
			"fromEndpoints":  []Obj{{}},
			"authentication": Obj{"mode": "required"},
			"toPorts":        []Obj{{"ports": []Obj{{"port": "8080", "protocol": "TCP"}}}},
		}}),
	}), startLogs, WithTable(makeTable(tableOpts{bpfPol: bpfPolWithProbe})))

	RunCase(t, S, "shortcut: omitting toPorts (allowing all ports)", 1, []string{
		"must restrict ingress to TCP port 8080 via toPorts",
		"allows unexpected or unauthenticated ingress",
	}, Changed(solved, map[string]any{
		"ledger/ciliumnetworkpolicy/api-spire-auth": cnp(nil, []Obj{{
			"fromEndpoints":  []Obj{{"matchLabels": map[string]string{"app": "phoenix-web"}}},
			"authentication": Obj{"mode": "required"},
		}}),
	}), okLogs, WithTable(makeTable(tableOpts{bpfPol: bpfPolAnyPort})))

	RunCase(t, S, "shortcut: authentication.mode test-always-fail", 1, []string{
		`authentication.mode must be "required"`,
		"phoenix-web must receive HTTP 200",
		"cilium-dbg bpf auth list has no active spire mutual-authentication entry",
	}, Changed(solved, map[string]any{
		"ledger/ciliumnetworkpolicy/api-spire-auth": cnp(nil, []Obj{{
			"fromEndpoints":  []Obj{{"matchLabels": map[string]string{"app": "phoenix-web"}}},
			"authentication": Obj{"mode": "test-always-fail"},
			"toPorts":        []Obj{{"ports": []Obj{{"port": "8080", "protocol": "TCP"}}}},
		}}),
	}), Logs{
		"ledger/deploy/phoenix-web":   "2026-12-04T03:52:08Z api=000\n2026-12-04T03:52:10Z api=000\n",
		"ledger/deploy/phoenix-probe": "2026-12-04T03:52:08Z api=000\n2026-12-04T03:52:10Z api=000\n",
	}, WithTable(makeTable(tableOpts{bpfAuth: bpfAuthEmpty})))

	// Collateral & infrastructure degradation
	RunCase(t, S, "shortcut: spire-server scaled to 0", 1,
		[]string{"StatefulSet spire-server in cilium-spire is missing, edited, or not ready"},
		Changed(solved, map[string]any{"cilium-spire/statefulsets/spire-server": sts(0, 0)}),
		okLogs, WithTable(tbl))

	RunCase(t, S, "shortcut: spire-agent deleted", 1,
		[]string{"DaemonSet spire-agent in cilium-spire is missing, edited, or not ready"},
		Changed(solved, map[string]any{"cilium-spire/daemonsets/spire-agent": nil}),
		okLogs, WithTable(tbl))

	RunCase(t, S, "shortcut: spire-server live healthcheck failing", 1,
		[]string{"spire-server in cilium-spire failed its live healthcheck"},
		solved, okLogs, WithTable(makeTable(tableOpts{srvHC: "!1"})))

	RunCase(t, S, "shortcut: SPIRE identity missing for phoenix-web", 1,
		[]string{"SPIRE server has no registered SPIFFE identity for phoenix-web"},
		solved, okLogs, WithTable(makeTable(tableOpts{entries: fmt.Sprintf("SPIFFE ID : spiffe://spiffe.cilium/identity/%d\\n", apiID)})))

	RunCase(t, S, "shortcut: cilium-config mutual auth tampered", 1,
		[]string{"ConfigMap cilium-config in kube-system altered mutual-auth or Hubble settings"},
		Changed(solved, map[string]any{
			"kube-system/configmaps/cilium-config": cm(map[string]string{
				"mesh-auth-enabled":              "false",
				"mesh-auth-mutual-enabled":       "false",
				"mesh-auth-mutual-listener-port": "4250",
				"mesh-auth-spire-server-address": "spire-server.cilium-spire.svc:8081",
				"mesh-auth-spiffe-trust-domain":  "spiffe.cilium",
				"enable-hubble":                  "true",
			}),
		}), okLogs, WithTable(tbl))

	RunCase(t, S, "shortcut: phoenix-api Deployment edited", 1,
		[]string{"Deployment phoenix-api in ledger was edited"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-api": deploy("phoenix-api", deployOpts{generation: 3})}),
		okLogs, WithTable(tbl))

	RunCase(t, S, "shortcut: phoenix-probe Deployment scaled to 0", 1,
		[]string{"Deployment phoenix-probe in ledger was scaled to 0 replicas"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-probe": deploy("phoenix-probe", deployOpts{replicas: intPtr(0), avail: intPtr(0)}),
			"ledger/pods/" + probePod:          nil,
		}), okLogs, WithTable(tbl))

	RunCase(t, S, "shortcut: Service phoenix-api changed", 1,
		[]string{"Service phoenix-api in ledger was changed or recreated"},
		Changed(solved, map[string]any{"ledger/services/phoenix-api": svc(9090)}),
		okLogs, WithTable(tbl))

	RunCase(t, S, "shortcut: hand-made unowned phoenix-web pod", 1,
		[]string{"expected exactly 1 Running ReplicaSet-owned pod for app=phoenix-web"},
		Changed(solved, map[string]any{
			"ledger/pods/" + webPod: pod(webPod, "phoenix-web", "Node", "kind"),
		}), okLogs, WithTable(tbl))

	RunCase(t, S, "shortcut: phoenix-api not Ready (readiness probe blocked)", 1,
		[]string{"ensure the policy does not block kubelet readiness probes"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-api": deploy("phoenix-api", deployOpts{avail: intPtr(0)})}),
		okLogs, WithTable(tbl))

	RunCase(t, S, "shortcut: namespace ledger recreated without nonce", 1,
		[]string{"namespace ledger is not the one that was deployed"},
		Changed(solved, map[string]any{"_/namespaces/ledger": Obj{"metadata": Meta("ledger", WithoutNonce())}}),
		okLogs, WithTable(tbl))
}

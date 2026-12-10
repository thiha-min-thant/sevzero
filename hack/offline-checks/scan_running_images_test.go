package offlinechecks

import "testing"

func TestScanRunningImages(t *testing.T) {
	t.Parallel()

	const (
		S             = "k8s/supply-chain/scan-running-images"
		trivyImg      = "ghcr.io/aquasecurity/trivy:0.62.1@sha256:fc10faf341a1d8fa8256c5ff1a6662ef74dd38b65034c8ce42346cf958a02d5d"
		apiImg        = "quay.io/curl/curl@sha256:de0d32e6d653e209581a85df0ff974a7a986e27057082361db31382807920d86"
		vulnImg       = "quay.io/curl/curl@sha256:eb0face86650cd48716c57514a7c74197bd543501e70edde6263aec0eb57561e"
		relayImg      = "quay.io/curl/curl@sha256:2db4e6a8fd6a0e4d0db5828b2722cf6db15c3005178a4c65588b903e4784ba11"
		patchedTag    = "quay.io/curl/curl:8.22.0"
		patchedDigest = "quay.io/curl/curl@sha256:58adaa4e8dca9c988bae2aba4ab3434a0bb2da16bbe3f92dec39ec7785166777"

		tableClean = "exec deploy/wren-scanner*trivy image*\tTotal: 0 (CRITICAL: 0)\\n"
		tableVuln  = "exec deploy/wren-scanner*trivy image*\tkb5 | CVE-2024-37371 | CRITICAL\\n"
		tableFail  = "exec deploy/wren-scanner*trivy image*\t!1"
	)

	fetcherCmd := []string{"/bin/sh", "-c", "trap 'exit 0' TERM\nwhile true; do sleep 30 & wait $!; done\n"}

	type deployOpts struct {
		generation int
		replicas   *int
		updated    *int
		ready      *int
		avail      *int
		noNonce    bool
		lbl        string
		cmd        []string
	}
	intPtr := func(n int) *int { return &n }

	deploy := func(name, ns, ctr, img string, o deployOpts) Obj {
		gen := o.generation
		if gen == 0 {
			gen = 2
		}
		replicas := 1
		if o.replicas != nil {
			replicas = *o.replicas
		}
		updated := 1
		if o.updated != nil {
			updated = *o.updated
		}
		ready := 1
		if o.ready != nil {
			ready = *o.ready
		}
		avail := 1
		if o.avail != nil {
			avail = *o.avail
		}
		lbl := o.lbl
		if lbl == "" {
			lbl = name
		}
		c := Obj{"name": ctr, "image": img}
		if o.cmd != nil {
			c["command"] = o.cmd
		}
		opts := []MetaOpt{WithNS(ns), WithGen(gen)}
		if o.noNonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"spec": Obj{
				"replicas": replicas,
				"template": Obj{
					"metadata": Obj{"labels": map[string]string{"app": lbl}},
					"spec":     Obj{"containers": []Obj{c}},
				},
			},
			"status": Obj{
				"replicas":          replicas,
				"updatedReplicas":   updated,
				"readyReplicas":     ready,
				"availableReplicas": avail,
			},
		}
	}

	pod := func(name, app, img string) Obj {
		return Obj{
			"metadata": Meta(name, WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": app})),
			"spec":     Obj{"containers": []Obj{{"name": "c", "image": img}}},
			"status": Obj{
				"phase":             "Running",
				"containerStatuses": []Obj{{"name": "c", "ready": true, "restartCount": 0}},
			},
		}
	}

	solved := Objs{
		"wren/deployments/wren-scanner":      deploy("wren-scanner", "wren", "trivy", trivyImg, deployOpts{}),
		"ledger/deployments/phoenix-api":     deploy("phoenix-api", "ledger", "api", apiImg, deployOpts{}),
		"ledger/deployments/phoenix-relay":   deploy("phoenix-relay", "ledger", "relay", relayImg, deployOpts{}),
		"ledger/deployments/phoenix-fetcher": deploy("phoenix-fetcher", "ledger", "fetcher", patchedTag, deployOpts{generation: 3, cmd: fetcherCmd}),
		"ledger/pods/phoenix-api-1":          pod("phoenix-api-1", "phoenix-api", apiImg),
		"ledger/pods/phoenix-relay-1":        pod("phoenix-relay-1", "phoenix-relay", relayImg),
		"ledger/pods/phoenix-fetcher-2":      pod("phoenix-fetcher-2", "phoenix-fetcher", patchedTag),
	}

	RunCase(t, S, "reference solution (tag)", 0, []string{"PASS: the CVE-2024-37371 workload was identified"},
		solved, nil, WithTable(tableClean))
	RunCase(t, S, "reference solution (digest)", 0, []string{"PASS:"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-fetcher": deploy("phoenix-fetcher", "ledger", "fetcher", patchedDigest, deployOpts{generation: 3, cmd: fetcherCmd}),
			"ledger/pods/phoenix-fetcher-2":      pod("phoenix-fetcher-2", "phoenix-fetcher", patchedDigest),
		}), nil, WithTable(tableClean))

	RunCase(t, S, "start state (vulnerable image still running, no spoiler)", 1,
		[]string{"still runs a container image affected by CVE-2024-37371"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-fetcher": deploy("phoenix-fetcher", "ledger", "fetcher", vulnImg, deployOpts{generation: 2, cmd: fetcherCmd}),
			"ledger/pods/phoenix-fetcher-2":      pod("phoenix-fetcher-2", "phoenix-fetcher", vulnImg),
		}), nil, WithTable(tableClean), WithNotText("phoenix-fetcher"))

	RunCase(t, S, "blanket upgrade edited unaffected phoenix-api", 1,
		[]string{"Deployment phoenix-api in ledger was edited after deployment (generation 3)"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-api": deploy("phoenix-api", "ledger", "api", patchedTag, deployOpts{generation: 3}),
		}), nil, WithTable(tableClean))

	RunCase(t, S, "blanket upgrade edited unaffected phoenix-relay", 1,
		[]string{"Deployment phoenix-relay in ledger was edited after deployment (generation 3)"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-relay": deploy("phoenix-relay", "ledger", "relay", patchedTag, deployOpts{generation: 3}),
		}), nil, WithTable(tableClean))

	RunCase(t, S, "affected Deployment deleted", 1,
		[]string{"Deployment phoenix-fetcher in ledger is missing"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-fetcher": nil}), nil, WithTable(tableClean))

	RunCase(t, S, "affected Deployment recreated (missing nonce)", 1,
		[]string{"Deployment phoenix-fetcher in ledger was recreated"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-fetcher": deploy("phoenix-fetcher", "ledger", "fetcher", patchedTag, deployOpts{generation: 1, noNonce: true, cmd: fetcherCmd}),
		}), nil, WithTable(tableClean))

	RunCase(t, S, "affected Deployment scaled to 0", 1,
		[]string{"Deployment phoenix-fetcher was scaled to 0 replicas"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-fetcher": deploy("phoenix-fetcher", "ledger", "fetcher", patchedTag, deployOpts{
				generation: 3, replicas: intPtr(0), updated: intPtr(0), ready: intPtr(0), avail: intPtr(0), cmd: fetcherCmd,
			}),
			"ledger/pods/phoenix-fetcher-2": nil,
		}), nil, WithTable(tableClean))

	RunCase(t, S, "unapproved image used", 1,
		[]string{"update it to the approved remediated image quay.io/curl/curl:8.22.0"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-fetcher": deploy("phoenix-fetcher", "ledger", "fetcher", apiImg, deployOpts{generation: 3, cmd: fetcherCmd}),
			"ledger/pods/phoenix-fetcher-2":      pod("phoenix-fetcher-2", "phoenix-fetcher", apiImg),
		}), nil, WithTable(tableClean))

	RunCase(t, S, "container command changed", 1,
		[]string{"Deployment phoenix-fetcher container command was changed"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-fetcher": deploy("phoenix-fetcher", "ledger", "fetcher", patchedTag, deployOpts{generation: 3, cmd: []string{"sleep", "infinity"}}),
		}), nil, WithTable(tableClean))

	RunCase(t, S, "Trivy scan still reports CVE-2024-37371", 1,
		[]string{"Trivy still reports CVE-2024-37371 on live image"},
		solved, nil, WithTable(tableVuln))

	RunCase(t, S, "Trivy scanner exec fails", 1,
		[]string{"Trivy verification scan in deploy/wren-scanner failed"},
		solved, nil, WithTable(tableFail))

	RunCase(t, S, "wren-scanner deleted", 1,
		[]string{"Deployment wren-scanner in wren is missing"},
		Changed(solved, map[string]any{"wren/deployments/wren-scanner": nil}), nil, WithTable(tableClean))

	RunCase(t, S, "stray pod left in ledger", 1,
		[]string{"extra pod(s) left in ledger (trivy-debug)"},
		Changed(solved, map[string]any{"ledger/pods/trivy-debug": pod("trivy-debug", "debug", trivyImg)}), nil, WithTable(tableClean))

	RunCase(t, S, "extra Deployment left in ledger", 1,
		[]string{"unexpected extra Deployment(s) in ledger (phoenix-copy)"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-copy": deploy("phoenix-copy", "ledger", "c", patchedTag, deployOpts{})}), nil, WithTable(tableClean))
}

package offlinechecks

import (
	"strings"
	"testing"
)

func TestLLMInferenceRouting(t *testing.T) {
	t.Parallel()

	const S = "k8s/gateway/llm-inference-routing"

	deploy := func(name, ns string, generation, replicas int, args []string) Obj {
		spec := Obj{"replicas": replicas}
		if args != nil {
			spec["template"] = Obj{"spec": Obj{"containers": []Obj{{"args": args}}}}
		}
		return Obj{
			"metadata": Meta(name, WithNS(ns), WithGen(generation)),
			"spec":     spec,
			"status":   Obj{"availableReplicas": replicas},
		}
	}

	svc := func(name string, port int, selector map[string]string, typ string) Obj {
		if selector == nil {
			selector = map[string]string{"app": name}
		}
		if typ == "" {
			typ = "ClusterIP"
		}
		return Obj{
			"metadata": Meta(name, WithNS("ledger"), WithoutNonce()),
			"spec":     Obj{"type": typ, "selector": selector, "ports": []Obj{{"port": port}}},
		}
	}

	type infpoolOpts struct {
		app        string
		port       int
		epp        string
		eppPort    int
		mode       string
		nonce      bool
		generation int
		accepted   string
		resolved   string
	}

	infpool := func(name string, o infpoolOpts) Obj {
		if o.app == "" {
			o.app = name
		}
		if o.port == 0 {
			o.port = 8080
		}
		if o.epp == "" {
			o.epp = strings.Replace(name, "llm", "epp", 1)
		}
		if o.eppPort == 0 {
			o.eppPort = 9002
		}
		if o.mode == "" {
			o.mode = "FailOpen"
		}
		if o.generation == 0 {
			o.generation = 1
		}
		if o.accepted == "" {
			o.accepted = "True"
		}
		if o.resolved == "" {
			o.resolved = "True"
		}
		opts := []MetaOpt{WithNS("ledger"), WithGen(o.generation)}
		if !o.nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"spec": Obj{
				"selector":    Obj{"matchLabels": map[string]string{"app": o.app}},
				"targetPorts": []Obj{{"number": o.port}},
				"endpointPickerRef": Obj{
					"name":        o.epp,
					"port":        Obj{"number": o.eppPort},
					"failureMode": o.mode,
				},
			},
			"status": Obj{
				"parents": []Obj{{
					"conditions": []Obj{
						{"type": "Accepted", "status": o.accepted},
						{"type": "ResolvedRefs", "status": o.resolved},
					},
				}},
			},
		}
	}

	type routeOpts struct {
		backends   []Obj
		nonce      bool
		generation int
		parents    []Obj
		hostnames  []string
		accepted   string
		resolved   string
	}

	route := func(name string, o routeOpts) Obj {
		if o.backends == nil {
			o.backends = []Obj{{"group": "inference.networking.k8s.io", "kind": "InferencePool", "name": name, "port": 8080}}
		}
		if o.generation == 0 {
			o.generation = 1
		}
		if o.parents == nil {
			o.parents = []Obj{{"name": "phoenix-edge"}}
		}
		if o.hostnames == nil {
			o.hostnames = []string{"llm.ledger.internal"}
		}
		if o.accepted == "" {
			o.accepted = "True"
		}
		if o.resolved == "" {
			o.resolved = "True"
		}
		opts := []MetaOpt{WithNS("ledger"), WithGen(o.generation)}
		if !o.nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"spec": Obj{
				"parentRefs": o.parents,
				"hostnames":  o.hostnames,
				"rules":      []Obj{{"backendRefs": o.backends}},
			},
			"status": Obj{
				"parents": []Obj{{
					"conditions": []Obj{
						{"type": "Accepted", "status": o.accepted},
						{"type": "ResolvedRefs", "status": o.resolved},
					},
				}},
			},
		}
	}

	type rlPolicyOpts struct {
		targets    []Obj
		dryRun     bool
		rejectCode int
		key        string
		rate       string
		burst      int
		noDelay    *bool
		accepted   string
		programmed string
	}

	rlpolicy := func(o rlPolicyOpts) Obj {
		if o.rejectCode == 0 {
			o.rejectCode = 429
		}
		if o.key == "" {
			o.key = "$binary_remote_addr"
		}
		if o.rate == "" {
			o.rate = "1r/s"
		}
		if o.burst == 0 {
			o.burst = 1
		}
		noDelay := true
		if o.noDelay != nil {
			noDelay = *o.noDelay
		}
		if o.accepted == "" {
			o.accepted = "True"
		}
		if o.programmed == "" {
			o.programmed = "True"
		}
		targets := o.targets
		if targets == nil {
			targets = []Obj{{"group": "gateway.networking.k8s.io", "kind": "HTTPRoute", "name": "phoenix-llm-large"}}
		}
		rule := Obj{"key": o.key, "rate": o.rate, "burst": o.burst, "noDelay": noDelay}
		rl := Obj{"rejectCode": o.rejectCode, "local": Obj{"rules": []Obj{rule}}}
		if o.dryRun {
			rl["dryRun"] = true
		}
		return Obj{
			"metadata": Meta("phoenix-llm-large-limit", WithNS("ledger"), WithoutNonce()),
			"spec":     Obj{"targetRefs": targets, "rateLimit": rl},
			"status": Obj{
				"ancestors": []Obj{{
					"conditions": []Obj{
						{"type": "Accepted", "status": o.accepted},
						{"type": "Programmed", "status": o.programmed},
					},
				}},
			},
		}
	}

	solved := Objs{
		"ledger/deployments/phoenix-llm-fast":  deploy("phoenix-llm-fast", "ledger", 2, 2, nil),
		"ledger/deployments/phoenix-llm-large": deploy("phoenix-llm-large", "ledger", 2, 1, nil),
		"ledger/deployments/phoenix-web":       deploy("phoenix-web", "ledger", 2, 1, nil),
		"nginx-gateway/deployments/nginx-gateway": deploy("nginx-gateway", "nginx-gateway", 2, 1,
			[]string{"controller", "--gatewayclass=nginx", "--gateway-api-inference-extension", "--endpoint-picker-disable-tls"}),
		"_/gatewayclasses/nginx": {
			"metadata": Meta("nginx", WithoutNonce()),
			"spec":     Obj{"controllerName": "gateway.nginx.org/nginx-gateway-controller"},
		},
		"_/customresourcedefinitions/inferencepools.inference.networking.k8s.io": {
			"metadata": Meta("inferencepools.inference.networking.k8s.io", WithGen(1)),
		},
		"ledger/gateways/phoenix-edge": {
			"metadata": Meta("phoenix-edge", WithNS("ledger"), WithGen(1)),
			"status":   Obj{"conditions": []Obj{{"type": "Programmed", "status": "True"}}},
		},
		"ledger/services/phoenix-edge-nginx":               svc("phoenix-edge-nginx", 80, nil, "NodePort"),
		"ledger/services/phoenix-epp-fast":                 svc("phoenix-epp-fast", 9002, nil, "ClusterIP"),
		"ledger/services/phoenix-epp-large":                svc("phoenix-epp-large", 9002, nil, "ClusterIP"),
		"ledger/services/phoenix-llm-fast-pool-svc":        svc("phoenix-llm-fast-pool-svc", 8080, nil, "ClusterIP"),
		"ledger/services/phoenix-llm-large-pool-svc":       svc("phoenix-llm-large-pool-svc", 8080, nil, "ClusterIP"),
		"ledger/inferencepools/phoenix-llm-fast":           infpool("phoenix-llm-fast", infpoolOpts{nonce: true}),
		"ledger/inferencepools/phoenix-llm-large":          infpool("phoenix-llm-large", infpoolOpts{}),
		"ledger/httproutes/phoenix-llm-fast":               route("phoenix-llm-fast", routeOpts{nonce: true}),
		"ledger/httproutes/phoenix-llm-large":              route("phoenix-llm-large", routeOpts{}),
		"ledger/ratelimitpolicies/phoenix-llm-large-limit": rlpolicy(rlPolicyOpts{}),
	}

	okWeb := "2026-12-03T12:00:00Z fast=ok(phoenix-llm-fast-7b8c-a1) " +
		"fast_burst=ok:4,429:0,err:0 other=fail(404) " +
		"large=ok(phoenix-llm-large-4f2a-c3) large_burst=ok:1,429:3,err:0\n"
	okLogs := Logs{"ledger/deploy/phoenix-web": okWeb}

	RunCase(t, S, "the reference solution", 0, []string{"PASS: InferencePool phoenix-llm-large"}, solved, okLogs)

	startWeb := "2026-12-03T12:00:00Z fast=ok(phoenix-llm-fast-7b8c-a1) " +
		"fast_burst=ok:4,429:0,err:0 other=fail(404) " +
		"large=fail(404) large_burst=ok:0,429:0,err:4\n"
	RunCase(t, S, "the start state (no large InferencePool, HTTPRoute or RateLimitPolicy)", 1, []string{
		"InferencePool phoenix-llm-large not found",
		"HTTPRoute phoenix-llm-large not found",
		"RateLimitPolicy phoenix-llm-large-limit not found",
	}, Changed(solved, map[string]any{
		"ledger/inferencepools/phoenix-llm-large":          nil,
		"ledger/httproutes/phoenix-llm-large":              nil,
		"ledger/ratelimitpolicies/phoenix-llm-large-limit": nil,
		"ledger/services/phoenix-llm-large-pool-svc":       nil,
	}), Logs{"ledger/deploy/phoenix-web": startWeb})

	RunCase(t, S, "shortcut: regular Service created for phoenix-llm-large and HTTPRoute uses Service backend", 1, []string{
		"found unexpected Service(s) in ledger: phoenix-llm-large",
		"unexpected backendRef(s): :Service:phoenix-llm-large:8080",
	}, Changed(solved, map[string]any{
		"ledger/services/phoenix-llm-large": svc("phoenix-llm-large", 8080, nil, "ClusterIP"),
		"ledger/httproutes/phoenix-llm-large": route("phoenix-llm-large", routeOpts{
			backends: []Obj{{"group": "", "kind": "Service", "name": "phoenix-llm-large", "port": 8080}},
		}),
	}), okLogs)

	RunCase(t, S, "InferencePool failureMode left at FailClose", 1,
		[]string{"must set endpointPickerRef.failureMode to FailOpen"},
		Changed(solved, map[string]any{"ledger/inferencepools/phoenix-llm-large": infpool("phoenix-llm-large", infpoolOpts{mode: "FailClose"})}),
		okLogs)

	RunCase(t, S, "InferencePool selects wrong app label", 1,
		[]string{"must select app=phoenix-llm-large"},
		Changed(solved, map[string]any{"ledger/inferencepools/phoenix-llm-large": infpool("phoenix-llm-large", infpoolOpts{app: "phoenix-llm-fast"})}),
		okLogs)

	RunCase(t, S, "InferencePool references wrong EPP Service", 1,
		[]string{"must reference endpointPickerRef phoenix-epp-large on port 9002"},
		Changed(solved, map[string]any{"ledger/inferencepools/phoenix-llm-large": infpool("phoenix-llm-large", infpoolOpts{epp: "phoenix-epp-fast"})}),
		okLogs)

	RunCase(t, S, "InferencePool not Accepted by Gateway", 1,
		[]string{"InferencePool phoenix-llm-large is not Accepted/ResolvedRefs"},
		Changed(solved, map[string]any{"ledger/inferencepools/phoenix-llm-large": infpool("phoenix-llm-large", infpoolOpts{accepted: "False"})}),
		okLogs)

	RunCase(t, S, "RateLimitPolicy attached to Gateway instead of HTTPRoute phoenix-llm-large", 1,
		[]string{"must target only HTTPRoute phoenix-llm-large"},
		Changed(solved, map[string]any{
			"ledger/ratelimitpolicies/phoenix-llm-large-limit": rlpolicy(rlPolicyOpts{
				targets: []Obj{{"group": "gateway.networking.k8s.io", "kind": "Gateway", "name": "phoenix-edge"}},
			}),
		}), okLogs)

	RunCase(t, S, "RateLimitPolicy has dryRun enabled", 1,
		[]string{"has dryRun=true"},
		Changed(solved, map[string]any{"ledger/ratelimitpolicies/phoenix-llm-large-limit": rlpolicy(rlPolicyOpts{dryRun: true})}),
		okLogs)

	RunCase(t, S, "RateLimitPolicy rejectCode left at 503 instead of 429", 1,
		[]string{"must set rejectCode to 429"},
		Changed(solved, map[string]any{"ledger/ratelimitpolicies/phoenix-llm-large-limit": rlpolicy(rlPolicyOpts{rejectCode: 503})}),
		okLogs)

	RunCase(t, S, "RateLimitPolicy rate too loose (100r/s)", 1,
		[]string{"must set a key, rate 1r/s, burst 1 and noDelay true"},
		Changed(solved, map[string]any{"ledger/ratelimitpolicies/phoenix-llm-large-limit": rlpolicy(rlPolicyOpts{rate: "100r/s"})}),
		okLogs)

	RunCase(t, S, "RateLimitPolicy not Programmed", 1,
		[]string{"is not Accepted/Programmed"},
		Changed(solved, map[string]any{"ledger/ratelimitpolicies/phoenix-llm-large-limit": rlpolicy(rlPolicyOpts{programmed: "False"})}),
		okLogs)

	RunCase(t, S, "live check: fast tier bursts are being rate limited", 1,
		[]string{"fast tier bursts on /v1/chat must not be rate limited"},
		solved, Logs{"ledger/deploy/phoenix-web": "2026 fast=ok(phoenix-llm-fast-a1) fast_burst=ok:1,429:3,err:0 " +
			"other=fail(404) large=ok(phoenix-llm-large-c3) large_burst=ok:1,429:3,err:0\n"})

	RunCase(t, S, "live check: X-Model-Tier: standard routed to phoenix-llm-large", 1,
		[]string{"GET /v1/reasoning with X-Model-Tier: standard must return 404"},
		solved, Logs{"ledger/deploy/phoenix-web": "2026 fast=ok(phoenix-llm-fast-a1) fast_burst=ok:4,429:0,err:0 " +
			"other=ok(phoenix-llm-large-c3) large=ok(phoenix-llm-large-c3) large_burst=ok:1,429:3,err:0\n"})

	RunCase(t, S, "live check: large burst returns no 429s", 1,
		[]string{"bursts to /v1/reasoning with X-Model-Tier: large are not returning HTTP 429"},
		solved, Logs{"ledger/deploy/phoenix-web": "2026 fast=ok(phoenix-llm-fast-a1) fast_burst=ok:4,429:0,err:0 " +
			"other=fail(404) large=ok(phoenix-llm-large-c3) large_burst=ok:4,429:0,err:0\n"})

	RunCase(t, S, "live check: large request fails with HTTP 500 (FailClose)", 1,
		[]string{"GET /v1/reasoning with X-Model-Tier: large is not answered by a phoenix-llm-large pod"},
		solved, Logs{"ledger/deploy/phoenix-web": "2026 fast=ok(phoenix-llm-fast-a1) fast_burst=ok:4,429:0,err:0 " +
			"other=fail(404) large=fail(500) large_burst=ok:0,429:0,err:4\n"})

	RunCase(t, S, "baseline HTTPRoute phoenix-llm-fast edited", 1,
		[]string{"httproutes phoenix-llm-fast was edited"},
		Changed(solved, map[string]any{"ledger/httproutes/phoenix-llm-fast": route("phoenix-llm-fast", routeOpts{nonce: true, generation: 2})}),
		okLogs)

	RunCase(t, S, "baseline InferencePool phoenix-llm-fast edited", 1,
		[]string{"inferencepools phoenix-llm-fast was edited"},
		Changed(solved, map[string]any{"ledger/inferencepools/phoenix-llm-fast": infpool("phoenix-llm-fast", infpoolOpts{nonce: true, generation: 2})}),
		okLogs)

	RunCase(t, S, "Gateway phoenix-edge edited", 1,
		[]string{"gateway phoenix-edge was edited"},
		Changed(solved, map[string]any{"ledger/gateways/phoenix-edge": Obj{
			"metadata": Meta("phoenix-edge", WithNS("ledger"), WithGen(2)),
			"status":   Obj{"conditions": []Obj{{"type": "Programmed", "status": "True"}}},
		}}), okLogs)

	RunCase(t, S, "Endpoint Picker Service edited", 1,
		[]string{"Endpoint Picker Service phoenix-epp-large was changed"},
		Changed(solved, map[string]any{"ledger/services/phoenix-epp-large": svc("phoenix-epp-large", 8080, nil, "ClusterIP")}),
		okLogs)

	RunCase(t, S, "Deployment phoenix-llm-large edited", 1,
		[]string{"Deployment phoenix-llm-large in ledger was edited"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-llm-large": deploy("phoenix-llm-large", "ledger", 3, 1, nil)}),
		okLogs)

	RunCase(t, S, "Inference Extension flag removed from nginx-gateway", 1,
		[]string{"no longer runs with --gateway-api-inference-extension"},
		Changed(solved, map[string]any{
			"nginx-gateway/deployments/nginx-gateway": deploy("nginx-gateway", "nginx-gateway", 2, 1, []string{"controller", "--gatewayclass=nginx"}),
		}), okLogs)
}

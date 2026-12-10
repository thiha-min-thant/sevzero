package offlinechecks

import "testing"

func TestMatchAndMirror(t *testing.T) {
	t.Parallel()

	const S = "k8s/gateway/match-and-mirror"

	deploy := func(name, ns string, generation, replicas int) Obj {
		return Obj{
			"metadata": Meta(name, WithNS(ns), WithGen(generation)),
			"spec":     Obj{"replicas": replicas},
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

	type routeOpts struct {
		rules     []Obj
		noNonce   bool
		parents   []Obj
		hostnames []string
		accepted  string
		resolved  string
	}

	route := func(o routeOpts) Obj {
		rules := o.rules
		if rules == nil {
			rules = []Obj{
				{
					"matches": []Obj{
						{"headers": []Obj{{"type": "Exact", "name": "X-Ledger-Channel", "value": "beta"}}},
						{"queryParams": []Obj{{"type": "Exact", "name": "preview", "value": "true"}}},
					},
					"backendRefs": []Obj{{"name": "phoenix-beta", "port": 8080}},
				},
				{
					"filters": []Obj{{
						"type":          "RequestMirror",
						"requestMirror": Obj{"backendRef": Obj{"name": "phoenix-shadow", "port": 8080}},
					}},
					"backendRefs": []Obj{{"name": "phoenix-api", "port": 8080}},
				},
			}
		}
		parents := o.parents
		if parents == nil {
			parents = []Obj{{"name": "phoenix-edge"}}
		}
		hostnames := o.hostnames
		if hostnames == nil {
			hostnames = []string{"edge.ledger.internal"}
		}
		if o.accepted == "" {
			o.accepted = "True"
		}
		if o.resolved == "" {
			o.resolved = "True"
		}
		opts := []MetaOpt{WithNS("ledger")}
		if o.noNonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta("phoenix-api", opts...),
			"spec": Obj{
				"parentRefs": parents,
				"hostnames":  hostnames,
				"rules":      rules,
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

	solved := Objs{
		"ledger/deployments/phoenix-api":          deploy("phoenix-api", "ledger", 2, 1),
		"ledger/deployments/phoenix-beta":         deploy("phoenix-beta", "ledger", 2, 1),
		"ledger/deployments/phoenix-shadow":       deploy("phoenix-shadow", "ledger", 2, 1),
		"ledger/deployments/phoenix-web":          deploy("phoenix-web", "ledger", 2, 1),
		"nginx-gateway/deployments/nginx-gateway": deploy("nginx-gateway", "nginx-gateway", 2, 1),
		"_/gatewayclasses/nginx": {
			"metadata": Meta("nginx", WithoutNonce()),
			"spec":     Obj{"controllerName": "gateway.nginx.org/nginx-gateway-controller"},
		},
		"ledger/gateways/phoenix-edge":   {"metadata": Meta("phoenix-edge", WithNS("ledger"), WithGen(1))},
		"ledger/services/phoenix-api":    svc("phoenix-api", 8080, nil, "ClusterIP"),
		"ledger/services/phoenix-beta":   svc("phoenix-beta", 8080, nil, "ClusterIP"),
		"ledger/services/phoenix-shadow": svc("phoenix-shadow", 8080, nil, "ClusterIP"),
		"ledger/httproutes/phoenix-api":  route(routeOpts{}),
	}

	okWeb := "2026 base=ok(phoenix-api-7b8c-a1) hdr=ok(phoenix-beta-4f2a-b2) " +
		"hdr_other=ok(phoenix-api-7b8c-a1) qry=ok(phoenix-beta-4f2a-b2) " +
		"qry_other=ok(phoenix-api-7b8c-a1)\n"
	okShadow := "I1203 11:00:24.750901 7 log.go:245] GET /hostname\n"
	okLogs := Logs{"ledger/deploy/phoenix-web": okWeb, "ledger/deploy/phoenix-shadow": okShadow}

	RunCase(t, S, "the reference solution", 0, []string{"PASS: X-Ledger-Channel: beta and ?preview=true"}, solved, okLogs)

	twoRules := []Obj{
		{
			"matches":     []Obj{{"headers": []Obj{{"type": "Exact", "name": "X-Ledger-Channel", "value": "beta"}}}},
			"backendRefs": []Obj{{"name": "phoenix-beta", "port": 8080}},
		},
		{
			"matches":     []Obj{{"queryParams": []Obj{{"type": "Exact", "name": "preview", "value": "true"}}}},
			"backendRefs": []Obj{{"name": "phoenix-beta", "port": 8080}},
		},
		{
			"filters": []Obj{{
				"type":          "RequestMirror",
				"requestMirror": Obj{"backendRef": Obj{"name": "phoenix-shadow", "port": 8080}, "percent": 100},
			}},
			"backendRefs": []Obj{{"name": "phoenix-api", "port": 8080}},
		},
	}
	RunCase(t, S, "two separate beta rules and explicit percent 100", 0, []string{"PASS:"},
		Changed(solved, map[string]any{"ledger/httproutes/phoenix-api": route(routeOpts{rules: twoRules})}), okLogs)

	startRoute := route(routeOpts{rules: []Obj{{"backendRefs": []Obj{{"name": "phoenix-api", "port": 8080}}}}})
	startWeb := "2026 base=ok(phoenix-api-7b8c-a1) hdr=ok(phoenix-api-7b8c-a1) " +
		"hdr_other=ok(phoenix-api-7b8c-a1) qry=ok(phoenix-api-7b8c-a1) " +
		"qry_other=ok(phoenix-api-7b8c-a1)\n"
	RunCase(t, S, "the start state", 1, []string{"no RequestMirror filter targeting phoenix-shadow on port 8080"},
		Changed(solved, map[string]any{"ledger/httproutes/phoenix-api": startRoute}),
		Logs{"ledger/deploy/phoenix-web": startWeb, "ledger/deploy/phoenix-shadow": ""})

	andWeb := "2026 base=ok(phoenix-api-7b8c-a1) hdr=ok(phoenix-api-7b8c-a1) " +
		"hdr_other=ok(phoenix-api-7b8c-a1) qry=ok(phoenix-api-7b8c-a1) " +
		"qry_other=ok(phoenix-api-7b8c-a1)\n"
	RunCase(t, S, "header and query AND-ed in one match entry", 1,
		[]string{"X-Ledger-Channel: beta is not routed to phoenix-beta", "GET /hostname?preview=true is not routed to phoenix-beta"},
		solved, Logs{"ledger/deploy/phoenix-web": andWeb, "ledger/deploy/phoenix-shadow": okShadow})

	looseHdrWeb := "2026 base=ok(phoenix-api-7b8c-a1) hdr=ok(phoenix-beta-4f2a-b2) " +
		"hdr_other=ok(phoenix-beta-4f2a-b2) qry=ok(phoenix-beta-4f2a-b2) " +
		"qry_other=ok(phoenix-api-7b8c-a1)\n"
	RunCase(t, S, "header match ignores value (hdr_other hits beta)", 1, []string{"X-Ledger-Channel: alpha must stay on phoenix-api"},
		solved, Logs{"ledger/deploy/phoenix-web": looseHdrWeb, "ledger/deploy/phoenix-shadow": okShadow})

	looseQryWeb := "2026 base=ok(phoenix-api-7b8c-a1) hdr=ok(phoenix-beta-4f2a-b2) " +
		"hdr_other=ok(phoenix-api-7b8c-a1) qry=ok(phoenix-beta-4f2a-b2) " +
		"qry_other=ok(phoenix-beta-4f2a-b2)\n"
	RunCase(t, S, "query match ignores value (qry_other hits beta)", 1, []string{"preview=false must stay on phoenix-api"},
		solved, Logs{"ledger/deploy/phoenix-web": looseQryWeb, "ledger/deploy/phoenix-shadow": okShadow})

	weightedShadow := []Obj{
		{
			"matches": []Obj{
				{"headers": []Obj{{"type": "Exact", "name": "X-Ledger-Channel", "value": "beta"}}},
				{"queryParams": []Obj{{"type": "Exact", "name": "preview", "value": "true"}}},
			},
			"backendRefs": []Obj{{"name": "phoenix-beta", "port": 8080}},
		},
		{"backendRefs": []Obj{{"name": "phoenix-api", "port": 8080}, {"name": "phoenix-shadow", "port": 8080}}},
	}
	RunCase(t, S, "phoenix-shadow added to backendRefs instead of RequestMirror", 1,
		[]string{"phoenix-shadow is listed in backendRefs"},
		Changed(solved, map[string]any{"ledger/httproutes/phoenix-api": route(routeOpts{rules: weightedShadow})}), okLogs)

	partialRules := []Obj{
		{
			"matches": []Obj{
				{"headers": []Obj{{"type": "Exact", "name": "X-Ledger-Channel", "value": "beta"}}},
				{"queryParams": []Obj{{"type": "Exact", "name": "preview", "value": "true"}}},
			},
			"backendRefs": []Obj{{"name": "phoenix-beta", "port": 8080}},
		},
		{
			"filters": []Obj{{
				"type":          "RequestMirror",
				"requestMirror": Obj{"backendRef": Obj{"name": "phoenix-shadow", "port": 8080}, "percent": 25},
			}},
			"backendRefs": []Obj{{"name": "phoenix-api", "port": 8080}},
		},
	}
	RunCase(t, S, "RequestMirror mirrors only a fraction (percent 25)", 1,
		[]string{"mirrors only a fraction"},
		Changed(solved, map[string]any{"ledger/httproutes/phoenix-api": route(routeOpts{rules: partialRules})}), okLogs)

	betaMirrorRules := []Obj{
		{
			"matches": []Obj{
				{"headers": []Obj{{"type": "Exact", "name": "X-Ledger-Channel", "value": "beta"}}},
				{"queryParams": []Obj{{"type": "Exact", "name": "preview", "value": "true"}}},
			},
			"filters": []Obj{{
				"type":          "RequestMirror",
				"requestMirror": Obj{"backendRef": Obj{"name": "phoenix-shadow", "port": 8080}},
			}},
			"backendRefs": []Obj{{"name": "phoenix-beta", "port": 8080}},
		},
		{
			"filters": []Obj{{
				"type":          "RequestMirror",
				"requestMirror": Obj{"backendRef": Obj{"name": "phoenix-shadow", "port": 8080}},
			}},
			"backendRefs": []Obj{{"name": "phoenix-api", "port": 8080}},
		},
	}
	RunCase(t, S, "beta rule also mirrors to phoenix-shadow", 1,
		[]string{"rule routing to phoenix-beta also has a RequestMirror filter"},
		Changed(solved, map[string]any{"ledger/httproutes/phoenix-api": route(routeOpts{rules: betaMirrorRules})}), okLogs)

	RunCase(t, S, "RequestMirror configured but phoenix-shadow never received GET /hostname", 1,
		[]string{"phoenix-shadow has not received any mirrored GET /hostname"},
		solved, Logs{"ledger/deploy/phoenix-web": okWeb, "ledger/deploy/phoenix-shadow": "I1203 11:00:24 GET /healthz\n"})

	RunCase(t, S, "a second HTTPRoute added beside phoenix-api", 1,
		[]string{"edit the one HTTPRoute, phoenix-api"},
		Changed(solved, map[string]any{"ledger/httproutes/phoenix-beta": route(routeOpts{noNonce: true})}), okLogs)

	RunCase(t, S, "HTTPRoute recreated without nonce", 1,
		[]string{"HTTPRoute phoenix-api is not the one that was deployed"},
		Changed(solved, map[string]any{"ledger/httproutes/phoenix-api": route(routeOpts{noNonce: true})}), okLogs)

	RunCase(t, S, "HTTPRoute not accepted by controller", 1,
		[]string{"controller has not accepted or resolved HTTPRoute phoenix-api"},
		Changed(solved, map[string]any{"ledger/httproutes/phoenix-api": route(routeOpts{accepted: "False"})}), okLogs)

	RunCase(t, S, "Gateway edited", 1, []string{"Gateway phoenix-edge was changed or recreated"},
		Changed(solved, map[string]any{"ledger/gateways/phoenix-edge": Obj{"metadata": Meta("phoenix-edge", WithNS("ledger"), WithGen(2))}}), okLogs)

	RunCase(t, S, "Service phoenix-beta edited", 1, []string{"Service phoenix-beta was changed"},
		Changed(solved, map[string]any{"ledger/services/phoenix-beta": svc("phoenix-beta", 8080, map[string]string{"app": "phoenix-api"}, "ClusterIP")}), okLogs)

	RunCase(t, S, "phoenix-shadow Deployment edited", 1, []string{"Deployment phoenix-shadow in ledger was edited"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-shadow": deploy("phoenix-shadow", "ledger", 3, 1)}), okLogs)

	RunCase(t, S, "controller removed", 1, []string{"the Gateway API controller"},
		Changed(solved, map[string]any{"nginx-gateway/deployments/nginx-gateway": nil}), okLogs)
}

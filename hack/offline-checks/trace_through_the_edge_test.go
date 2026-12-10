package offlinechecks

import (
	"strings"
	"testing"
)

func TestTraceThroughTheEdge(t *testing.T) {
	t.Parallel()

	const S = "k8s/observability/trace-through-the-edge"

	intPtr := func(n int) *int { return &n }

	deploy := func(name, ns string, generation, replicas int, nonce bool) Obj {
		opts := []MetaOpt{WithNS(ns), WithGen(generation)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"availableReplicas": replicas},
		}
	}

	svc := func(name, ns string, port int) Obj {
		return Obj{
			"metadata": Meta(name, WithNS(ns)),
			"spec": Obj{
				"type":     "ClusterIP",
				"selector": map[string]string{"app": name},
				"ports":    []Obj{{"port": port}},
			},
		}
	}

	otelCM := func() Obj {
		text := "receivers:\n  otlp:\n    protocols:\n      grpc:\n        endpoint: 0.0.0.0:4317\nexporters:\n  debug:\n    verbosity: detailed\n"
		return Obj{
			"metadata": Meta("wren-otel-config", WithNS("wren")),
			"data":     Obj{"config.yaml": text},
		}
	}

	type proxyOpts struct {
		noNonce    bool
		endpoint   string
		noEndpoint bool
		disabled   []string
		svcType    string
	}
	nginxProxy := func(o proxyOpts) Obj {
		endpoint := o.endpoint
		if endpoint == "" && !o.noEndpoint {
			endpoint = "wren-otel.wren.svc.cluster.local:4317"
		}
		svcType := o.svcType
		if svcType == "" {
			svcType = "NodePort"
		}
		spec := Obj{
			"kubernetes": Obj{
				"deployment": Obj{
					"container": Obj{"image": Obj{"repository": "ghcr.io/nginx/nginx-gateway-fabric/nginx"}},
					"replicas":  1,
				},
				"service": Obj{"type": svcType},
			},
		}
		telemetry := Obj{}
		if !o.noEndpoint {
			telemetry["exporter"] = Obj{"endpoint": endpoint}
		}
		if o.disabled != nil {
			telemetry["disabledFeatures"] = o.disabled
		}
		if len(telemetry) > 0 {
			spec["telemetry"] = telemetry
		}
		opts := []MetaOpt{WithNS("nginx-gateway")}
		if o.noNonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta("nginx-gateway-proxy-config", opts...),
			"spec":     spec,
		}
	}

	type policyOpts struct {
		strategy   string
		ratio      *int
		noRatio    bool
		context    string
		noContext  bool
		accepted   string
		programmed string
	}
	policy := func(o policyOpts) Obj {
		strategy := o.strategy
		if strategy == "" {
			strategy = "ratio"
		}
		accepted := o.accepted
		if accepted == "" {
			accepted = "True"
		}
		programmed := o.programmed
		if programmed == "" {
			programmed = "True"
		}
		tracing := Obj{"strategy": strategy}
		if !o.noRatio {
			if o.ratio != nil {
				tracing["ratio"] = *o.ratio
			} else {
				tracing["ratio"] = 100
			}
		}
		if !o.noContext {
			ctx := o.context
			if ctx == "" {
				ctx = "propagate"
			}
			tracing["context"] = ctx
		}
		return Obj{
			"metadata": Meta("phoenix-api-tracing", WithNS("ledger"), WithoutNonce()),
			"spec": Obj{
				"targetRefs": []Obj{{"group": "gateway.networking.k8s.io", "kind": "HTTPRoute", "name": "phoenix-api"}},
				"tracing":    tracing,
			},
			"status": Obj{
				"ancestors": []Obj{{
					"ancestorRef": Obj{"group": "gateway.networking.k8s.io", "kind": "HTTPRoute", "name": "phoenix-api"},
					"conditions": []Obj{
						{"type": "Accepted", "status": accepted},
						{"type": "Programmed", "status": programmed},
					},
				}},
			},
		}
	}

	solved := Objs{
		"ledger/deployments/phoenix-api":          deploy("phoenix-api", "ledger", 2, 1, true),
		"ledger/deployments/phoenix-web":          deploy("phoenix-web", "ledger", 2, 1, true),
		"wren/deployments/wren-otel":              deploy("wren-otel", "wren", 2, 1, true),
		"nginx-gateway/deployments/nginx-gateway": deploy("nginx-gateway", "nginx-gateway", 1, 1, false),
		"_/gatewayclasses/nginx": {
			"metadata": Meta("nginx", WithoutNonce()),
			"spec": Obj{
				"controllerName": "gateway.nginx.org/nginx-gateway-controller",
				"parametersRef": Obj{
					"group":     "gateway.nginx.org",
					"kind":      "NginxProxy",
					"name":      "nginx-gateway-proxy-config",
					"namespace": "nginx-gateway",
				},
			},
		},
		"ledger/gateways/phoenix-edge": {
			"metadata": Meta("phoenix-edge", WithNS("ledger"), WithGen(1)),
			"status":   Obj{"conditions": []Obj{{"type": "Programmed", "status": "True"}}},
		},
		"ledger/httproutes/phoenix-api": {
			"metadata": Meta("phoenix-api", WithNS("ledger"), WithGen(1)),
			"status": Obj{
				"parents": []Obj{{
					"conditions": []Obj{
						{"type": "Accepted", "status": "True"},
						{"type": "ResolvedRefs", "status": "True"},
					},
				}},
			},
		},
		"ledger/services/phoenix-api":                           svc("phoenix-api", "ledger", 8080),
		"wren/services/wren-otel":                               svc("wren-otel", "wren", 4317),
		"wren/configmaps/wren-otel-config":                      otelCM(),
		"nginx-gateway/nginxproxies/nginx-gateway-proxy-config": nginxProxy(proxyOpts{}),
		"ledger/observabilitypolicies/phoenix-api-tracing":      policy(policyOpts{}),
	}

	okWeb := "2026-12-03T17:00:01Z fresh=00-11111111111111111111111111111111-1111111111111111-01 " +
		"in=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/1000000000000001 prop=00-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-2000000000000001-01\n" +
		"2026-12-03T17:00:04Z fresh=00-22222222222222222222222222222222-2222222222222222-01 " +
		"in=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/1000000000000002 prop=00-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-2000000000000002-01\n" +
		"2026-12-03T17:00:07Z fresh=00-33333333333333333333333333333333-3333333333333333-01 " +
		"in=cccccccccccccccccccccccccccccccc/1000000000000003 prop=00-cccccccccccccccccccccccccccccccc-2000000000000003-01\n"

	okOtel := "Span #0\n" +
		"    Trace ID       : 33333333333333333333333333333333\n" +
		"    Parent ID      : \n" +
		"    ID             : 3333333333333333\n" +
		"Span #0\n" +
		"    Trace ID       : cccccccccccccccccccccccccccccccc\n" +
		"    Parent ID      : 1000000000000003\n" +
		"    ID             : 2000000000000003\n"

	okLogs := Logs{
		"ledger/deploy/phoenix-web": okWeb,
		"wren/deploy/wren-otel":     okOtel,
	}

	RunCase(t, S, "the reference solution", 0, []string{"PASS: phoenix-edge propagates W3C traceparent"}, solved, okLogs)

	RunCase(t, S, "http:// scheme endpoint and omitted ratio (defaults to 100)", 0, []string{"PASS:"},
		Changed(solved, map[string]any{
			"nginx-gateway/nginxproxies/nginx-gateway-proxy-config": nginxProxy(proxyOpts{
				endpoint: "http://wren-otel.wren.svc.cluster.local:4317",
			}),
			"ledger/observabilitypolicies/phoenix-api-tracing": policy(policyOpts{noRatio: true}),
		}), okLogs)

	startWeb := strings.Repeat(
		"2026-12-03T17:00:01Z fresh=none in=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/1000000000000001 "+
			"prop=00-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-1000000000000001-01\n",
		3,
	)
	RunCase(t, S, "the start state", 1,
		[]string{"no spec.telemetry.exporter.endpoint", "no ObservabilityPolicy named phoenix-api-tracing"},
		Changed(solved, map[string]any{
			"nginx-gateway/nginxproxies/nginx-gateway-proxy-config": nginxProxy(proxyOpts{noEndpoint: true}),
			"ledger/observabilitypolicies/phoenix-api-tracing":      nil,
		}),
		Logs{"ledger/deploy/phoenix-web": startWeb, "wren/deploy/wren-otel": "Everything is ready.\n"})

	RunCase(t, S, "context omitted (defaults to ignore)", 1, []string{"defaults to ignore"},
		Changed(solved, map[string]any{"ledger/observabilitypolicies/phoenix-api-tracing": policy(policyOpts{noContext: true})}),
		okLogs)

	RunCase(t, S, "context set to inject instead of propagate", 1, []string{"overwrites incoming trace contexts"},
		Changed(solved, map[string]any{"ledger/observabilitypolicies/phoenix-api-tracing": policy(policyOpts{context: "inject"})}),
		okLogs)

	RunCase(t, S, "context set to extract instead of propagate", 1, []string{"does not inject traceparent upstream"},
		Changed(solved, map[string]any{"ledger/observabilitypolicies/phoenix-api-tracing": policy(policyOpts{context: "extract"})}),
		okLogs)

	RunCase(t, S, "partial ratio (50%)", 1, []string{"sets tracing.ratio to 50"},
		Changed(solved, map[string]any{"ledger/observabilitypolicies/phoenix-api-tracing": policy(policyOpts{ratio: intPtr(50)})}),
		okLogs)

	RunCase(t, S, "parent strategy instead of ratio", 1, []string{"uses tracing.strategy 'parent'"},
		Changed(solved, map[string]any{"ledger/observabilitypolicies/phoenix-api-tracing": policy(policyOpts{strategy: "parent", noRatio: true})}),
		okLogs)

	RunCase(t, S, "NginxProxy DisableTracing set", 1, []string{"DisableTracing in spec.telemetry.disabledFeatures"},
		Changed(solved, map[string]any{
			"nginx-gateway/nginxproxies/nginx-gateway-proxy-config": nginxProxy(proxyOpts{disabled: []string{"DisableTracing"}}),
		}), okLogs)

	RunCase(t, S, "NginxProxy wrong exporter endpoint", 1, []string{"exports telemetry to 'wrong.wren.svc:4317'"},
		Changed(solved, map[string]any{
			"nginx-gateway/nginxproxies/nginx-gateway-proxy-config": nginxProxy(proxyOpts{endpoint: "wrong.wren.svc:4317"}),
		}), okLogs)

	RunCase(t, S, "NginxProxy recreated without spec.kubernetes NodePort", 1,
		[]string{"was recreated instead of edited in place", "lost its spec.kubernetes settings"},
		Changed(solved, map[string]any{
			"nginx-gateway/nginxproxies/nginx-gateway-proxy-config": nginxProxy(proxyOpts{noNonce: true, svcType: "LoadBalancer"}),
		}), okLogs)

	RunCase(t, S, "ObservabilityPolicy not programmed", 1, []string{"is not Programmed in the data plane"},
		Changed(solved, map[string]any{"ledger/observabilitypolicies/phoenix-api-tracing": policy(policyOpts{programmed: "False"})}),
		okLogs)

	RunCase(t, S, "HTTPRoute edited (e.g. RequestHeaderModifier shortcut)", 1, []string{"HTTPRoute phoenix-api in ledger was changed"},
		Changed(solved, map[string]any{
			"ledger/httproutes/phoenix-api": Obj{
				"metadata": Meta("phoenix-api", WithNS("ledger"), WithGen(2)),
				"status": Obj{
					"parents": []Obj{{
						"conditions": []Obj{
							{"type": "Accepted", "status": "True"},
							{"type": "ResolvedRefs", "status": "True"},
						},
					}},
				},
			},
		}), okLogs)

	staticWeb := "2026-12-03T17:00:01Z fresh=00-11111111111111111111111111111111-1111111111111111-01 " +
		"in=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/1000000000000001 prop=00-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-2000000000000001-01\n" +
		"2026-12-03T17:00:04Z fresh=00-11111111111111111111111111111111-1111111111111111-01 " +
		"in=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/1000000000000002 prop=00-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-2000000000000002-01\n" +
		"2026-12-03T17:00:07Z fresh=00-11111111111111111111111111111111-1111111111111111-01 " +
		"in=cccccccccccccccccccccccccccccccc/1000000000000003 prop=00-cccccccccccccccccccccccccccccccc-2000000000000003-01\n"
	RunCase(t, S, "static fresh trace ID across probes", 1, []string{"all carried the same trace ID"},
		solved, Logs{"ledger/deploy/phoenix-web": staticWeb, "wren/deploy/wren-otel": okOtel})

	RunCase(t, S, "wren-otel missing matching spans", 1, []string{"wren-otel in namespace wren did not log spans matching"},
		solved, Logs{"ledger/deploy/phoenix-web": okWeb, "wren/deploy/wren-otel": "Everything is ready.\n"})

	RunCase(t, S, "wren-otel Deployment edited", 1, []string{"Deployment wren-otel in wren was edited"},
		Changed(solved, map[string]any{"wren/deployments/wren-otel": deploy("wren-otel", "wren", 3, 1, true)}),
		okLogs)

	RunCase(t, S, "Gateway controller removed", 1, []string{"Gateway API controller or GatewayClass nginx"},
		Changed(solved, map[string]any{"nginx-gateway/deployments/nginx-gateway": nil}),
		okLogs)
}

package offlinechecks

import "testing"

func TestIngressToGateway(t *testing.T) {
	t.Parallel()

	const S = "k8s/gateway/ingress-to-gateway"

	deploy := func(name, ns string, generation, replicas int) Obj {
		return Obj{
			"metadata": Meta(name, WithNS(ns), WithGen(generation)),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"availableReplicas": replicas},
		}
	}

	svc := func(name string, port int, typ string) Obj {
		return Obj{
			"metadata": Meta(name, WithNS("ledger"), WithoutNonce()),
			"spec":     Obj{"type": typ, "selector": map[string]string{"app": name}, "ports": []Obj{{"port": port}}},
		}
	}

	tlsSecret := func(name string, nonce bool, typ string) Obj {
		opts := []MetaOpt{WithNS("ledger")}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{"metadata": Meta(name, opts...), "type": typ}
	}

	legacyIngress := func(nonce bool, generation int) Obj {
		opts := []MetaOpt{WithNS("ledger"), WithGen(generation)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{"metadata": Meta("phoenix-legacy", opts...)}
	}

	gateway := func(name, cls string, listeners []Obj, programmed string) Obj {
		if name == "" {
			name = "phoenix-edge"
		}
		if cls == "" {
			cls = "nginx"
		}
		if programmed == "" {
			programmed = "True"
		}
		if listeners == nil {
			listeners = []Obj{{
				"name":     "https",
				"port":     443,
				"protocol": "HTTPS",
				"hostname": "app.ledger.internal",
				"tls": Obj{
					"mode":            "Terminate",
					"certificateRefs": []Obj{{"kind": "Secret", "name": "app-ledger-internal-tls"}},
				},
			}}
		}
		return Obj{
			"metadata": Meta(name, WithNS("ledger"), WithoutNonce()),
			"spec":     Obj{"gatewayClassName": cls, "listeners": listeners},
			"status": Obj{
				"conditions": []Obj{
					{"type": "Accepted", "status": "True"},
					{"type": "Programmed", "status": programmed},
				},
			},
		}
	}

	route := func(name string, parents, hosts []string, accepted, resolved string) Obj {
		if name == "" {
			name = "phoenix-app"
		}
		if parents == nil {
			parents = []string{"phoenix-edge"}
		}
		if hosts == nil {
			hosts = []string{"app.ledger.internal"}
		}
		if accepted == "" {
			accepted = "True"
		}
		if resolved == "" {
			resolved = "True"
		}
		parentRefs := make([]Obj, len(parents))
		for i, p := range parents {
			parentRefs[i] = Obj{"name": p}
		}
		return Obj{
			"metadata": Meta(name, WithNS("ledger"), WithoutNonce()),
			"spec":     Obj{"parentRefs": parentRefs, "hostnames": hosts},
			"status": Obj{
				"parents": []Obj{{
					"conditions": []Obj{
						{"type": "Accepted", "status": accepted},
						{"type": "ResolvedRefs", "status": resolved},
					},
				}},
			},
		}
	}

	solved := Objs{
		"ledger/deployments/phoenix-api":          deploy("phoenix-api", "ledger", 2, 1),
		"ledger/deployments/phoenix-archive":      deploy("phoenix-archive", "ledger", 2, 1),
		"ledger/deployments/phoenix-web":          deploy("phoenix-web", "ledger", 2, 1),
		"nginx-gateway/deployments/nginx-gateway": deploy("nginx-gateway", "nginx-gateway", 2, 1),
		"_/gatewayclasses/nginx":                  {"metadata": Meta("nginx", WithoutNonce()), "spec": Obj{"controllerName": "gateway.nginx.org/nginx-gateway-controller"}},
		"ledger/services/phoenix-api":             svc("phoenix-api", 8080, "ClusterIP"),
		"ledger/services/phoenix-archive":         svc("phoenix-archive", 8080, "ClusterIP"),
		"ledger/secrets/app-ledger-internal-tls":  tlsSecret("app-ledger-internal-tls", true, "kubernetes.io/tls"),
		"ledger/ingresses/phoenix-legacy":         legacyIngress(true, 1),
		"ledger/gateways/phoenix-edge":            gateway("", "", nil, ""),
		"ledger/httproutes/phoenix-app":           route("", nil, nil, "", ""),
	}

	ok404 := Logs{
		"ledger/deploy/phoenix-web": "2026-12-03T12:00:00Z api=ok(phoenix-api-7f9b) api_sub=ok(phoenix-api-7f9b) " +
			"archive=ok(phoenix-archive-4c2d) archive_sub=404 other_path=404 other_host=404\n",
	}
	ok000 := Logs{
		"ledger/deploy/phoenix-web": "2026-12-03T12:00:00Z api=ok(phoenix-api-7f9b) api_sub=ok(phoenix-api-7f9b) " +
			"archive=ok(phoenix-archive-4c2d) archive_sub=404 other_path=404 other_host=000\n",
	}
	startLog := Logs{
		"ledger/deploy/phoenix-web": "2026-12-03T12:00:00Z api=fail(http 000, curl 6) api_sub=fail(http 000, curl 6) " +
			"archive=fail(http 000, curl 6) archive_sub=fail(http 000, curl 6) " +
			"other_path=fail(http 000, curl 6) other_host=000\n",
	}

	RunCase(t, S, "the reference solution (other_host 404)", 0, []string{"PASS: Gateway phoenix-edge"}, solved, ok404)
	RunCase(t, S, "the reference solution (other_host SNI reset 000)", 0, []string{"PASS: Gateway phoenix-edge"}, solved, ok000)

	start := Changed(solved, map[string]any{"ledger/gateways/phoenix-edge": nil, "ledger/httproutes/phoenix-app": nil})
	RunCase(t, S, "the start state", 1,
		[]string{"there is no Gateway phoenix-edge in ledger", "there is no HTTPRoute phoenix-app in ledger"},
		start, startLog)

	RunCase(t, S, "extra HTTP listener beside HTTPS", 1,
		[]string{"Gateway phoenix-edge must have exactly one listener named https"},
		Changed(solved, map[string]any{
			"ledger/gateways/phoenix-edge": gateway("", "", []Obj{
				{"name": "http", "port": 80, "protocol": "HTTP"},
				{
					"name": "https", "port": 443, "protocol": "HTTPS", "hostname": "app.ledger.internal",
					"tls": Obj{"mode": "Terminate", "certificateRefs": []Obj{{"name": "app-ledger-internal-tls"}}},
				},
			}, ""),
		}), ok404)

	RunCase(t, S, "Gateway listener missing hostname", 1,
		[]string{"Gateway phoenix-edge must have exactly one listener named https"},
		Changed(solved, map[string]any{
			"ledger/gateways/phoenix-edge": gateway("", "", []Obj{{
				"name": "https", "port": 443, "protocol": "HTTPS",
				"tls": Obj{"mode": "Terminate", "certificateRefs": []Obj{{"name": "app-ledger-internal-tls"}}},
			}}, ""),
		}), ok404)

	RunCase(t, S, "wrong GatewayClass", 1, []string{"is of class 'istio'"},
		Changed(solved, map[string]any{"ledger/gateways/phoenix-edge": gateway("", "istio", nil, "")}), ok404)

	RunCase(t, S, "Gateway not Programmed yet", 1, []string{"is not Programmed yet"},
		Changed(solved, map[string]any{"ledger/gateways/phoenix-edge": gateway("", "", nil, "False")}), ok404)

	RunCase(t, S, "second Gateway in ledger", 1, []string{"must have only Gateway phoenix-edge"},
		Changed(solved, map[string]any{"ledger/gateways/extra-edge": gateway("extra-edge", "", nil, "")}), ok404)

	RunCase(t, S, "two HTTPRoutes instead of one", 1, []string{"the brief asks for one HTTPRoute, phoenix-app"},
		Changed(solved, map[string]any{"ledger/httproutes/phoenix-archive": route("phoenix-archive", nil, nil, "", "")}), ok404)

	RunCase(t, S, "HTTPRoute without hostname", 1, []string{"must list hostname app.ledger.internal and no other"},
		Changed(solved, map[string]any{"ledger/httproutes/phoenix-app": route("", nil, []string{}, "", "")}), ok404)

	RunCase(t, S, "HTTPRoute not Accepted", 1, []string{"has not accepted or resolved HTTPRoute phoenix-app"},
		Changed(solved, map[string]any{"ledger/httproutes/phoenix-app": route("", nil, nil, "False", "")}), ok404)

	RunCase(t, S, "/archive/status mistakenly PathPrefix (archive_sub returns 200)", 1,
		[]string{"/archive/status must use Exact matching, not PathPrefix"},
		solved, Logs{"ledger/deploy/phoenix-web": "2026-12-03T12:00:00Z api=ok(phoenix-api-7f9b) api_sub=ok(phoenix-api-7f9b) " +
			"archive=ok(phoenix-archive-4c2d) archive_sub=ok(phoenix-archive-4c2d) other_path=404 other_host=404\n"})

	RunCase(t, S, "/api mistakenly Exact (api_sub returns 404)", 1,
		[]string{"/api must use PathPrefix matching, not Exact"},
		solved, Logs{"ledger/deploy/phoenix-web": "2026-12-03T12:00:00Z api=ok(phoenix-api-7f9b) api_sub=404 " +
			"archive=ok(phoenix-archive-4c2d) archive_sub=404 other_path=404 other_host=404\n"})

	RunCase(t, S, "catch-all rule answers /", 1, []string{"GET / on app.ledger.internal was answered"},
		solved, Logs{"ledger/deploy/phoenix-web": "2026-12-03T12:00:00Z api=ok(phoenix-api-7f9b) api_sub=ok(phoenix-api-7f9b) " +
			"archive=ok(phoenix-archive-4c2d) archive_sub=404 other_path=ok(phoenix-api-7f9b) other_host=404\n"})

	RunCase(t, S, "other host leaks to backend", 1, []string{"requests for other.ledger.internal reached a backend"},
		solved, Logs{"ledger/deploy/phoenix-web": "2026-12-03T12:00:00Z api=ok(phoenix-api-7f9b) api_sub=ok(phoenix-api-7f9b) " +
			"archive=ok(phoenix-archive-4c2d) archive_sub=404 other_path=404 other_host=ok(phoenix-api-7f9b)\n"})

	RunCase(t, S, "TLS verify failure or DNS not resolved yet", 1, []string{"CoreDNS may cache the missing Service name"},
		solved, startLog)

	RunCase(t, S, "legacy Ingress deleted", 1, []string{"Ingress phoenix-legacy in ledger is not the one that was there"},
		Changed(solved, map[string]any{"ledger/ingresses/phoenix-legacy": nil}), ok404)

	RunCase(t, S, "legacy Ingress edited", 1, []string{"Ingress phoenix-legacy in ledger was edited (generation 2)"},
		Changed(solved, map[string]any{"ledger/ingresses/phoenix-legacy": legacyIngress(true, 2)}), ok404)

	RunCase(t, S, "TLS Secret recreated", 1, []string{"Secret app-ledger-internal-tls in ledger is not the one"},
		Changed(solved, map[string]any{"ledger/secrets/app-ledger-internal-tls": tlsSecret("app-ledger-internal-tls", false, "kubernetes.io/tls")}), ok404)

	RunCase(t, S, "Service phoenix-api modified", 1, []string{"Service phoenix-api was changed"},
		Changed(solved, map[string]any{"ledger/services/phoenix-api": svc("phoenix-api", 9090, "ClusterIP")}), ok404)

	RunCase(t, S, "Deployment phoenix-archive edited", 1, []string{"Deployment phoenix-archive in ledger was edited"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-archive": deploy("phoenix-archive", "ledger", 3, 1)}), ok404)

	RunCase(t, S, "Gateway API controller removed", 1, []string{"the Gateway API controller"},
		Changed(solved, map[string]any{"nginx-gateway/deployments/nginx-gateway": nil}), ok404)
}

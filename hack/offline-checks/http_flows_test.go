package offlinechecks

import (
	"fmt"
	"strings"
	"testing"
)

func TestHTTPFlows(t *testing.T) {
	t.Parallel()

	const S = "k8s/observability/http-flows"

	deploy := func(name string, gen, replicas, available int, nonce bool) Obj {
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

	service := func(svcType string, selector map[string]string, port int) Obj {
		if svcType == "" {
			svcType = "ClusterIP"
		}
		if selector == nil {
			selector = map[string]string{"app": "phoenix-api"}
		}
		return Obj{
			"metadata": Meta("phoenix-api", WithNS("ledger"), WithoutNonce()),
			"spec":     Obj{"type": svcType, "selector": selector, "ports": []Obj{{"port": port}}},
		}
	}

	ds := func(name string, ready int) Obj {
		return Obj{"metadata": Meta(name, WithNS("kube-system"), WithoutNonce()), "status": Obj{"numberReady": ready}}
	}

	cnp := func(name string, matchLabels map[string]string) Obj {
		if name == "" {
			name = "api-http-flows"
		}
		if matchLabels == nil {
			matchLabels = map[string]string{"app": "phoenix-api"}
		}
		return Obj{
			"metadata": Meta(name, WithNS("ledger"), WithoutNonce()),
			"spec":     Obj{"endpointSelector": Obj{"matchLabels": matchLabels}},
		}
	}

	flow := func(verdict, method, path string) string {
		return fmt.Sprintf(
			`{"flow":{"verdict":"%s","Type":"L7","l7":{"type":"REQUEST","http":{"method":"%s","url":"http://phoenix-api.ledger.svc.cluster.local:8080%s","protocol":"HTTP/1.1"}}}}`,
			verdict, method, path,
		)
	}

	hubbleTable := func(flows []string) string {
		return "*hubble observe*\t" + strings.Join(flows, `\n`) + "\n"
	}

	allFlows := []string{
		flow("FORWARDED", "GET", "/hostname"),
		flow("FORWARDED", "GET", "/healthz"),
		flow("DROPPED", "POST", "/hostname"),
		flow("DROPPED", "GET", "/clientip"),
	}

	logs := func(web, reporter string) Logs {
		return Logs{
			"ledger/deploy/phoenix-web":      fmt.Sprintf("2026-12-03T12:00:00Z %s\n", web),
			"ledger/deploy/phoenix-reporter": fmt.Sprintf("2026-12-03T12:00:00Z %s\n", reporter),
		}
	}

	solved := Objs{
		"ledger/deployments/phoenix-api":            deploy("phoenix-api", 2, 1, 1, true),
		"ledger/deployments/phoenix-web":            deploy("phoenix-web", 2, 1, 1, true),
		"ledger/deployments/phoenix-reporter":       deploy("phoenix-reporter", 2, 1, 1, true),
		"ledger/services/phoenix-api":               service("ClusterIP", nil, 8080),
		"kube-system/daemonsets/cilium":             ds("cilium", 1),
		"kube-system/daemonsets/cilium-envoy":       ds("cilium-envoy", 1),
		"ledger/ciliumnetworkpolicy/api-http-flows": cnp("api-http-flows", nil),
	}

	okLogs := logs("hostname=200 healthz=200 post=403 clientip=403", "hostname=000")
	okTable := hubbleTable(allFlows)

	RunCase(t, S, "the reference solution", 0, []string{"PASS: Hubble records HTTP-level flows"}, solved, okLogs, WithTable(okTable))
	RunCase(t, S, "canonical k8s: label prefix on endpointSelector", 0, []string{"PASS: Hubble records HTTP-level flows"},
		Changed(solved, map[string]any{"ledger/ciliumnetworkpolicy/api-http-flows": cnp("api-http-flows", map[string]string{"k8s:app": "phoenix-api"})}),
		okLogs, WithTable(okTable))
	RunCase(t, S, "the start state (no policy, no HTTP flows)", 1,
		[]string{"there is no CiliumNetworkPolicy api-http-flows in ledger", "Hubble recorded no HTTP-level flows"},
		Changed(solved, map[string]any{"ledger/ciliumnetworkpolicy/api-http-flows": nil}),
		logs("hostname=200 healthz=200 post=200 clientip=200", "hostname=200"),
		WithTable(hubbleTable(nil)), WithNotText("rules.http"))
	RunCase(t, S, "L4-only policy (no rules.http, zero Hubble HTTP flows)", 1,
		[]string{
			"phoenix-web must get 200 for GET /hostname and GET /healthz and 403 for POST /hostname and GET /clientip",
			"Hubble recorded no HTTP-level flows",
		},
		solved, logs("hostname=200 healthz=200 post=200 clientip=200", "hostname=000"),
		WithTable(hubbleTable(nil)))
	RunCase(t, S, "allow-all L7 policy (rules.http: [{}])", 1,
		[]string{
			"phoenix-web must get 200",
			"Hubble did not record a DROPPED HTTP POST /hostname flow",
			"Hubble did not record a DROPPED HTTP GET /clientip flow",
		},
		solved, logs("hostname=200 healthz=200 post=200 clientip=200", "hostname=000"),
		WithTable(hubbleTable([]string{
			flow("FORWARDED", "GET", "/hostname"),
			flow("FORWARDED", "GET", "/healthz"),
			flow("FORWARDED", "POST", "/hostname"),
			flow("FORWARDED", "GET", "/clientip"),
		})))
	RunCase(t, S, "method omitted (POST /hostname still forwarded)", 1,
		[]string{"phoenix-web must get 200", "Hubble did not record a DROPPED HTTP POST /hostname flow"},
		solved, logs("hostname=200 healthz=200 post=200 clientip=403", "hostname=000"),
		WithTable(hubbleTable([]string{
			flow("FORWARDED", "GET", "/hostname"),
			flow("FORWARDED", "GET", "/healthz"),
			flow("FORWARDED", "POST", "/hostname"),
			flow("DROPPED", "GET", "/clientip"),
		})))
	RunCase(t, S, "path omitted (GET /clientip still forwarded)", 1,
		[]string{"phoenix-web must get 200", "Hubble did not record a DROPPED HTTP GET /clientip flow"},
		solved, logs("hostname=200 healthz=200 post=403 clientip=200", "hostname=000"),
		WithTable(hubbleTable([]string{
			flow("FORWARDED", "GET", "/hostname"),
			flow("FORWARDED", "GET", "/healthz"),
			flow("DROPPED", "POST", "/hostname"),
			flow("FORWARDED", "GET", "/clientip"),
		})))
	RunCase(t, S, "GET /healthz omitted", 1,
		[]string{"phoenix-web must get 200", "Hubble did not record a FORWARDED HTTP GET /healthz flow"},
		solved, logs("hostname=200 healthz=403 post=403 clientip=403", "hostname=000"),
		WithTable(hubbleTable([]string{
			flow("FORWARDED", "GET", "/hostname"),
			flow("DROPPED", "GET", "/healthz"),
			flow("DROPPED", "POST", "/hostname"),
			flow("DROPPED", "GET", "/clientip"),
		})))
	RunCase(t, S, "GET /hostname omitted", 1,
		[]string{"phoenix-web must get 200", "Hubble did not record a FORWARDED HTTP GET /hostname flow"},
		solved, logs("hostname=403 healthz=200 post=403 clientip=403", "hostname=000"),
		WithTable(hubbleTable([]string{
			flow("DROPPED", "GET", "/hostname"),
			flow("FORWARDED", "GET", "/healthz"),
			flow("DROPPED", "POST", "/hostname"),
			flow("DROPPED", "GET", "/clientip"),
		})))
	RunCase(t, S, "fromEndpoints omitted (phoenix-reporter gets 200)", 1,
		[]string{"phoenix-reporter must get no connection at all (hostname=000)"},
		solved, logs("hostname=200 healthz=200 post=403 clientip=403", "hostname=200"),
		WithTable(okTable))
	RunCase(t, S, "endpointSelector does not select phoenix-api", 1,
		[]string{"CiliumNetworkPolicy api-http-flows must select the phoenix-api pods"},
		Changed(solved, map[string]any{"ledger/ciliumnetworkpolicy/api-http-flows": cnp("api-http-flows", map[string]string{"app": "phoenix-web"})}),
		okLogs, WithTable(okTable))
	RunCase(t, S, "extra CiliumNetworkPolicy in ledger", 1,
		[]string{"there are extra policies in ledger (extra-cnp)"},
		Changed(solved, map[string]any{"ledger/ciliumnetworkpolicy/extra-cnp": cnp("extra-cnp", nil)}),
		okLogs, WithTable(okTable))
	RunCase(t, S, "extra NetworkPolicy in ledger", 1,
		[]string{"there are extra policies in ledger (allow-all)"},
		Changed(solved, map[string]any{"ledger/networkpolicies/allow-all": Obj{"metadata": Meta("allow-all", WithNS("ledger"), WithoutNonce())}}),
		okLogs, WithTable(okTable))
	RunCase(t, S, "phoenix-api not Ready", 1,
		[]string{"phoenix-api is no longer Ready"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-api": deploy("phoenix-api", 2, 1, 0, true)}),
		okLogs, WithTable(okTable))
	RunCase(t, S, "phoenix-api Deployment edited", 1,
		[]string{"Deployment phoenix-api in ledger was edited after it was deployed (generation 3)"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-api": deploy("phoenix-api", 3, 1, 1, true)}),
		okLogs, WithTable(okTable))
	RunCase(t, S, "phoenix-web Deployment recreated", 1,
		[]string{"Deployment phoenix-web in ledger is not the one that was deployed"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-web": deploy("phoenix-web", 2, 1, 1, false)}),
		okLogs, WithTable(okTable))
	RunCase(t, S, "phoenix-reporter Deployment scaled to 0", 1,
		[]string{"Deployment phoenix-reporter in ledger was scaled to 0 replicas"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-reporter": deploy("phoenix-reporter", 2, 0, 1, true)}),
		okLogs, WithTable(okTable))
	RunCase(t, S, "Service phoenix-api changed", 1,
		[]string{"Service phoenix-api was changed"},
		Changed(solved, map[string]any{"ledger/services/phoenix-api": service("ClusterIP", nil, 8081)}),
		okLogs, WithTable(okTable))
	RunCase(t, S, "Cilium agent removed", 1,
		[]string{"the Cilium agent (DaemonSet cilium in kube-system) is gone or not ready"},
		Changed(solved, map[string]any{"kube-system/daemonsets/cilium": ds("cilium", 0)}),
		okLogs, WithTable(okTable))
	RunCase(t, S, "Cilium L7 proxy (cilium-envoy) not ready", 1,
		[]string{"the Cilium L7 proxy (DaemonSet cilium-envoy in kube-system) is gone or not ready"},
		Changed(solved, map[string]any{"kube-system/daemonsets/cilium-envoy": ds("cilium-envoy", 0)}),
		okLogs, WithTable(okTable))
}

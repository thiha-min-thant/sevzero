package offlinechecks

import "testing"

func TestBackendTLS(t *testing.T) {
	t.Parallel()

	const (
		S      = "k8s/gateway/backend-tls"
		tEarly = "2026-12-03T10:00:00Z"
		tGW    = "2026-12-03T10:01:00Z"
		tLate  = "2026-12-03T10:05:00Z"
	)

	deploy := func(name, ns string, generation, replicas, avail int) Obj {
		return Obj{
			"metadata": Meta(name, WithNS(ns), WithGen(generation)),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"availableReplicas": avail},
		}
	}

	svc := func(name string, port, target int, selector map[string]string, typ string, nonce bool) Obj {
		if selector == nil {
			selector = map[string]string{"app": name}
		}
		opts := []MetaOpt{WithNS("ledger")}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"spec": Obj{
				"type":     typ,
				"selector": selector,
				"ports":    []Obj{{"name": "https", "port": port, "targetPort": target}},
			},
		}
	}

	cmCA := func(nonce, immutable bool, ts, crt string) Obj {
		opts := []MetaOpt{WithNS("ledger")}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		m := Meta("ledger-backend-ca", opts...)
		m["creationTimestamp"] = ts
		data := map[string]string{}
		if crt != "" {
			data["ca.crt"] = crt
		}
		return Obj{"metadata": m, "data": data, "immutable": immutable}
	}

	secTLS := func(nonce bool, typ string, immutable bool, ts, crt, key string) Obj {
		opts := []MetaOpt{WithNS("ledger")}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		m := Meta("phoenix-api-backend-tls", opts...)
		m["creationTimestamp"] = ts
		return Obj{
			"metadata":  m,
			"type":      typ,
			"data":      map[string]string{"tls.crt": crt, "tls.key": key},
			"immutable": immutable,
		}
	}

	gateway := func(name, programmed string, generation int, ts string, nonce bool) Obj {
		opts := []MetaOpt{WithNS("ledger"), WithGen(generation)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		m := Meta(name, opts...)
		m["creationTimestamp"] = ts
		return Obj{
			"metadata": m,
			"status": Obj{
				"conditions": []Obj{
					{"type": "Accepted", "status": "True"},
					{"type": "Programmed", "status": programmed},
				},
			},
		}
	}

	route := func(name, accepted, resolved string, generation int, nonce bool) Obj {
		opts := []MetaOpt{WithNS("ledger"), WithGen(generation)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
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

	type btlspOpts struct {
		name       string
		targetRefs []Obj
		hostname   string
		caRefs     []Obj
		wellKnown  string
		sans       []Obj
		accepted   string
		resolved   string
	}
	btlsp := func(o btlspOpts) Obj {
		if o.name == "" {
			o.name = "phoenix-api-tls"
		}
		if o.hostname == "" {
			o.hostname = "api-backend.ledger.internal"
		}
		if o.accepted == "" {
			o.accepted = "True"
		}
		if o.resolved == "" {
			o.resolved = "True"
		}
		val := Obj{"hostname": o.hostname}
		if o.wellKnown != "" {
			val["wellKnownCACertificates"] = o.wellKnown
		}
		if o.caRefs != nil {
			val["caCertificateRefs"] = o.caRefs
		} else if o.wellKnown == "" {
			val["caCertificateRefs"] = []Obj{{"group": "", "kind": "ConfigMap", "name": "ledger-backend-ca"}}
		}
		if o.sans != nil {
			val["subjectAltNames"] = o.sans
		}
		targetRefs := o.targetRefs
		if targetRefs == nil {
			targetRefs = []Obj{{"group": "", "kind": "Service", "name": "phoenix-api"}}
		}
		return Obj{
			"metadata": Meta(o.name, WithNS("ledger"), WithoutNonce()),
			"spec": Obj{
				"targetRefs": targetRefs,
				"validation": val,
			},
			"status": Obj{
				"ancestors": []Obj{{
					"ancestorRef": Obj{
						"group":     "gateway.networking.k8s.io",
						"kind":      "Gateway",
						"name":      "phoenix-edge",
						"namespace": "ledger",
					},
					"conditions": []Obj{
						{"type": "Accepted", "status": o.accepted},
						{"type": "ResolvedRefs", "status": o.resolved},
					},
				}},
			},
		}
	}

	const defaultCA = "-----BEGIN CERTIFICATE-----\nCA\n-----END CERTIFICATE-----\n"

	solved := Objs{
		"ledger/deployments/phoenix-api":          deploy("phoenix-api", "ledger", 2, 1, 1),
		"ledger/deployments/phoenix-web":          deploy("phoenix-web", "ledger", 2, 1, 1),
		"nginx-gateway/deployments/nginx-gateway": deploy("nginx-gateway", "nginx-gateway", 2, 1, 1),
		"_/gatewayclasses/nginx": {
			"metadata": Meta("nginx", WithoutNonce()),
			"spec":     Obj{"controllerName": "gateway.nginx.org/nginx-gateway-controller"},
		},
		"ledger/services/phoenix-api":               svc("phoenix-api", 8443, 8443, nil, "ClusterIP", true),
		"ledger/gateways/phoenix-edge":              gateway("phoenix-edge", "True", 1, tGW, true),
		"ledger/httproutes/phoenix-api":             route("phoenix-api", "True", "True", 1, true),
		"ledger/configmaps/ledger-backend-ca":       cmCA(true, true, tEarly, defaultCA),
		"ledger/secrets/phoenix-api-backend-tls":    secTLS(true, "kubernetes.io/tls", true, tEarly, "Q1JU", "S0VZ"),
		"ledger/backendtlspolicies/phoenix-api-tls": btlsp(btlspOpts{}),
	}

	okLogs := Logs{
		"ledger/deploy/phoenix-web": "2026-12-03T17:00:00Z api=ok(phoenix-api-7455db4b5-abcde)\n" +
			"2026-12-03T17:00:02Z api=ok(phoenix-api-7455db4b5-abcde)\n",
	}
	fail400Logs := Logs{
		"ledger/deploy/phoenix-web": "2026-12-03T17:00:00Z api=fail(http 400, curl 0)\n" +
			"2026-12-03T17:00:02Z api=fail(http 400, curl 0)\n",
	}
	fail502Logs := Logs{
		"ledger/deploy/phoenix-web": "2026-12-03T17:00:00Z api=fail(http 502, curl 0)\n" +
			"2026-12-03T17:00:02Z api=fail(http 502, curl 0)\n",
	}

	RunCase(t, S, "the reference solution", 0, []string{"PASS: BackendTLSPolicy phoenix-api-tls verifies phoenix-api"}, solved, okLogs)

	RunCase(t, S, "optional sectionName https accepted", 0, []string{"PASS: BackendTLSPolicy phoenix-api-tls"},
		Changed(solved, map[string]any{"ledger/backendtlspolicies/phoenix-api-tls": btlsp(btlspOpts{
			targetRefs: []Obj{{"group": "", "kind": "Service", "name": "phoenix-api", "sectionName": "https"}},
		})}), okLogs)

	RunCase(t, S, "matching subjectAltNames Hostname accepted", 0, []string{"PASS: BackendTLSPolicy phoenix-api-tls"},
		Changed(solved, map[string]any{"ledger/backendtlspolicies/phoenix-api-tls": btlsp(btlspOpts{
			sans: []Obj{{"type": "Hostname", "hostname": "api-backend.ledger.internal"}},
		})}), okLogs)

	RunCase(t, S, "the start state (no BackendTLSPolicy)", 1,
		[]string{"there is no BackendTLSPolicy named phoenix-api-tls in namespace ledger"},
		Changed(solved, map[string]any{"ledger/backendtlspolicies/phoenix-api-tls": nil}), fail400Logs)

	RunCase(t, S, "wellKnownCACertificates System instead of ledger-backend-ca", 1,
		[]string{
			"sets wellKnownCACertificates (System)",
			"caCertificateRefs must reference only core ConfigMap ledger-backend-ca",
		},
		Changed(solved, map[string]any{"ledger/backendtlspolicies/phoenix-api-tls": btlsp(btlspOpts{wellKnown: "System"})}), fail502Logs)

	RunCase(t, S, "wrong validation hostname", 1,
		[]string{"spec.validation.hostname must be api-backend.ledger.internal"},
		Changed(solved, map[string]any{"ledger/backendtlspolicies/phoenix-api-tls": btlsp(btlspOpts{hostname: "wrong.ledger.internal"})}), fail502Logs)

	RunCase(t, S, "wrong caCertificateRefs ConfigMap name", 1,
		[]string{"caCertificateRefs must reference only core ConfigMap ledger-backend-ca"},
		Changed(solved, map[string]any{"ledger/backendtlspolicies/phoenix-api-tls": btlsp(btlspOpts{
			caRefs: []Obj{{"group": "", "kind": "ConfigMap", "name": "other-ca"}},
		})}), fail502Logs)

	RunCase(t, S, "wrong caCertificateRefs kind (Secret instead of ConfigMap)", 1,
		[]string{"caCertificateRefs must reference only core ConfigMap ledger-backend-ca"},
		Changed(solved, map[string]any{"ledger/backendtlspolicies/phoenix-api-tls": btlsp(btlspOpts{
			caRefs: []Obj{{"group": "", "kind": "Secret", "name": "ledger-backend-ca"}},
		})}), fail502Logs)

	RunCase(t, S, "wrong targetRef Service", 1,
		[]string{"spec.targetRefs must target only core Service phoenix-api"},
		Changed(solved, map[string]any{"ledger/backendtlspolicies/phoenix-api-tls": btlsp(btlspOpts{
			targetRefs: []Obj{{"group": "", "kind": "Service", "name": "phoenix-other"}},
		})}), okLogs)

	RunCase(t, S, "extra BackendTLSPolicy added in ledger", 1,
		[]string{"expected only BackendTLSPolicy phoenix-api-tls in ledger"},
		Changed(solved, map[string]any{"ledger/backendtlspolicies/extra-tls": btlsp(btlspOpts{name: "extra-tls"})}), okLogs)

	RunCase(t, S, "wildcard subjectAltNames rejected", 1,
		[]string{"spec.validation.subjectAltNames must be empty or match only Hostname api-backend.ledger.internal"},
		Changed(solved, map[string]any{"ledger/backendtlspolicies/phoenix-api-tls": btlsp(btlspOpts{
			sans: []Obj{{"type": "Hostname", "hostname": "*.ledger.internal"}},
		})}), okLogs)

	RunCase(t, S, "BackendTLSPolicy not accepted/resolved by controller", 1,
		[]string{"is not Accepted and ResolvedRefs for Gateway phoenix-edge"},
		Changed(solved, map[string]any{"ledger/backendtlspolicies/phoenix-api-tls": btlsp(btlspOpts{accepted: "False", resolved: "False"})}), fail502Logs)

	RunCase(t, S, "phoenix-api switched to plain HTTP (Deployment edited)", 1,
		[]string{"Deployment phoenix-api in ledger was edited"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-api": deploy("phoenix-api", "ledger", 3, 1, 1)}), okLogs)

	RunCase(t, S, "phoenix-web edited", 1,
		[]string{"Deployment phoenix-web in ledger was edited"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-web": deploy("phoenix-web", "ledger", 3, 1, 1)}), okLogs)

	RunCase(t, S, "Gateway phoenix-edge edited", 1,
		[]string{"gateway phoenix-edge in ledger was edited (generation 2)"},
		Changed(solved, map[string]any{"ledger/gateways/phoenix-edge": gateway("phoenix-edge", "True", 2, tGW, true)}), okLogs)

	RunCase(t, S, "HTTPRoute phoenix-api edited", 1,
		[]string{"httproute phoenix-api in ledger was edited (generation 2)"},
		Changed(solved, map[string]any{"ledger/httproutes/phoenix-api": route("phoenix-api", "True", "True", 2, true)}), okLogs)

	RunCase(t, S, "Service phoenix-api changed to port 8080", 1,
		[]string{"Service phoenix-api in ledger was changed or recreated"},
		Changed(solved, map[string]any{"ledger/services/phoenix-api": svc("phoenix-api", 8080, 8080, nil, "ClusterIP", true)}), okLogs)

	RunCase(t, S, "CA ConfigMap recreated mutable", 1,
		[]string{"ConfigMap ledger-backend-ca in ledger was changed, recreated or removed"},
		Changed(solved, map[string]any{"ledger/configmaps/ledger-backend-ca": cmCA(true, false, tEarly, defaultCA)}), okLogs)

	RunCase(t, S, "CA ConfigMap recreated after Gateway", 1,
		[]string{"ConfigMap ledger-backend-ca in ledger was changed, recreated or removed"},
		Changed(solved, map[string]any{"ledger/configmaps/ledger-backend-ca": cmCA(true, true, tLate, defaultCA)}), okLogs)

	RunCase(t, S, "backend TLS Secret recreated after Gateway", 1,
		[]string{"Secret phoenix-api-backend-tls in ledger was changed, recreated or removed"},
		Changed(solved, map[string]any{"ledger/secrets/phoenix-api-backend-tls": secTLS(true, "kubernetes.io/tls", true, tLate, "Q1JU", "S0VZ")}), okLogs)

	RunCase(t, S, "phoenix-web still receiving HTTP 502", 1,
		[]string{"phoenix-web is not receiving HTTP 200 answers from phoenix-api"},
		solved, fail502Logs)

	RunCase(t, S, "Gateway API controller removed", 1,
		[]string{"the Gateway API controller"},
		Changed(solved, map[string]any{"nginx-gateway/deployments/nginx-gateway": nil}), okLogs)
}

package offlinechecks

import "testing"

func TestExpiredCertificate(t *testing.T) {
	t.Parallel()

	const (
		S      = "k8s/gateway/expired-certificate"
		oldCrt = "RVhQSVJFRA=="
		oldKey = "T0xES0VZ"
		newCrt = "UkVORVdFRA=="
		newKey = "TkVXS0VZ"
		tEarly = "2026-12-03T10:00:00Z"
		tGW    = "2026-12-03T10:01:00Z"
		tLate  = "2026-12-03T10:05:00Z"
	)

	deploy := func(name, ns string, gen, replicas int) Obj {
		return Obj{
			"metadata": Meta(name, WithNS(ns), WithGen(gen)),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"availableReplicas": replicas},
		}
	}

	svc := func(name string, port int, selector map[string]string, typ string) Obj {
		if name == "" {
			name = "phoenix-api"
		}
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

	cmCA := func(nonce, immutable bool, ts string) Obj {
		opts := []MetaOpt{WithNS("ledger")}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		m := Meta("ledger-edge-ca", opts...)
		m["creationTimestamp"] = ts
		return Obj{
			"metadata":  m,
			"data":      Obj{"ca.pem": "Q0E="},
			"immutable": immutable,
		}
	}

	tlsNext := func(nonce bool, typ string, immutable bool, ts, crt, key string) Obj {
		opts := []MetaOpt{WithNS("ledger")}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		m := Meta("api-ledger-internal-tls-next", opts...)
		m["creationTimestamp"] = ts
		return Obj{
			"metadata":  m,
			"type":      typ,
			"data":      Obj{"tls.crt": crt, "tls.key": key},
			"immutable": immutable,
		}
	}

	tlsCur := func(typ, crt, key string) Obj {
		return Obj{
			"metadata": Meta("api-ledger-internal-tls", WithNS("ledger"), WithoutNonce()),
			"type":     typ,
			"data":     Obj{"tls.crt": crt, "tls.key": key},
		}
	}

	gateway := func(resolved, programmed string, gen int, ts string) Obj {
		m := Meta("phoenix-edge", WithNS("ledger"), WithGen(gen))
		m["creationTimestamp"] = ts
		return Obj{
			"metadata": m,
			"status": Obj{
				"conditions": []Obj{
					{"type": "Accepted", "status": "True"},
					{"type": "Programmed", "status": programmed},
				},
				"listeners": []Obj{
					{"name": "http", "conditions": []Obj{{"type": "ResolvedRefs", "status": "True"}}},
					{"name": "https", "conditions": []Obj{
						{"type": "ResolvedRefs", "status": resolved},
						{"type": "Programmed", "status": programmed},
					}},
				},
			},
		}
	}

	solved := Objs{
		"ledger/deployments/phoenix-api":              deploy("phoenix-api", "ledger", 2, 1),
		"ledger/deployments/phoenix-web":              deploy("phoenix-web", "ledger", 2, 1),
		"nginx-gateway/deployments/nginx-gateway":     deploy("nginx-gateway", "nginx-gateway", 2, 1),
		"_/gatewayclasses/nginx":                      {"metadata": Meta("nginx", WithoutNonce()), "spec": Obj{"controllerName": "gateway.nginx.org/nginx-gateway-controller"}},
		"ledger/services/phoenix-api":                 svc("phoenix-api", 8080, nil, "ClusterIP"),
		"ledger/gateways/phoenix-edge":                gateway("True", "True", 1, tGW),
		"ledger/httproutes/phoenix-api":               {"metadata": Meta("phoenix-api", WithNS("ledger"), WithGen(1))},
		"ledger/configmaps/ledger-edge-ca":            cmCA(true, true, tEarly),
		"ledger/secrets/api-ledger-internal-tls-next": tlsNext(true, "kubernetes.io/tls", true, tEarly, newCrt, newKey),
		"ledger/secrets/api-ledger-internal-tls":      tlsCur("kubernetes.io/tls", newCrt, newKey),
	}
	okLog := Logs{"ledger/deploy/phoenix-web": "2026 https=ok(phoenix-api-5d9c7-x2x) http=ok\n"}
	badLog := Logs{"ledger/deploy/phoenix-web": "2026 https=fail(http 000, curl 60) http=ok\n"}

	RunCase(t, S, "the reference solution", 0, []string{"PASS: api-ledger-internal-tls holds the renewed certificate"}, solved, okLog)

	RunCase(t, S, "the start state (expired certificate still in place)", 1,
		[]string{"does not hold the renewed certificate and key from api-ledger-internal-tls-next"},
		Changed(solved, map[string]any{"ledger/secrets/api-ledger-internal-tls": tlsCur("kubernetes.io/tls", oldCrt, oldKey)}), badLog)

	RunCase(t, S, "active Secret missing", 1, []string{"Secret api-ledger-internal-tls is missing"},
		Changed(solved, map[string]any{"ledger/secrets/api-ledger-internal-tls": nil}), badLog)

	RunCase(t, S, "active Secret recreated as Opaque instead of kubernetes.io/tls", 1,
		[]string{"has type Opaque; it must be kubernetes.io/tls"},
		Changed(solved, map[string]any{"ledger/secrets/api-ledger-internal-tls": tlsCur("Opaque", newCrt, newKey)}), okLog)

	RunCase(t, S, "active Secret updated cert only, forgot matching key", 1,
		[]string{"does not hold the renewed certificate and key"},
		Changed(solved, map[string]any{"ledger/secrets/api-ledger-internal-tls": tlsCur("kubernetes.io/tls", newCrt, oldKey)}), badLog)

	RunCase(t, S, "Gateway edited to point at -next instead of rotating active Secret", 1,
		[]string{"gateway phoenix-edge in ledger was edited (generation 2)"},
		Changed(solved, map[string]any{"ledger/gateways/phoenix-edge": gateway("True", "True", 2, tGW)}), okLog)

	RunCase(t, S, "CA ConfigMap recreated after Gateway with self-signed CA (even with nonce copied)", 1,
		[]string{"ConfigMap ledger-edge-ca was changed, recreated or removed"},
		Changed(solved, map[string]any{"ledger/configmaps/ledger-edge-ca": cmCA(true, true, tLate)}), okLog)

	RunCase(t, S, "CA ConfigMap recreated mutable", 1,
		[]string{"ConfigMap ledger-edge-ca was changed, recreated or removed"},
		Changed(solved, map[string]any{"ledger/configmaps/ledger-edge-ca": cmCA(true, false, tEarly)}), okLog)

	RunCase(t, S, "staged renewal Secret deleted", 1,
		[]string{"Secret api-ledger-internal-tls-next is not the PKI team's staged renewal"},
		Changed(solved, map[string]any{"ledger/secrets/api-ledger-internal-tls-next": nil}), okLog)

	RunCase(t, S, "staged renewal Secret recreated later", 1,
		[]string{"Secret api-ledger-internal-tls-next is not the PKI team's staged renewal"},
		Changed(solved, map[string]any{"ledger/secrets/api-ledger-internal-tls-next": tlsNext(true, "kubernetes.io/tls", true, tLate, newCrt, newKey)}), okLog)

	RunCase(t, S, "phoenix-web edited (e.g. curl -k)", 1,
		[]string{"Deployment phoenix-web in ledger was edited"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-web": deploy("phoenix-web", "ledger", 3, 1)}), okLog)

	RunCase(t, S, "HTTPRoute edited", 1, []string{"httproute phoenix-api in ledger was edited"},
		Changed(solved, map[string]any{"ledger/httproutes/phoenix-api": Obj{"metadata": Meta("phoenix-api", WithNS("ledger"), WithGen(2))}}), okLog)

	RunCase(t, S, "Gateway https listener not resolved", 1,
		[]string{"Gateway phoenix-edge is not Programmed with its https listener resolved"},
		Changed(solved, map[string]any{"ledger/gateways/phoenix-edge": gateway("False", "False", 1, tGW)}), badLog)

	RunCase(t, S, "Secret updated but caller still fails HTTPS", 1,
		[]string{"phoenix-web must be answered by phoenix-api on https"},
		solved, badLog)

	RunCase(t, S, "controller removed", 1, []string{"the Gateway API controller"},
		Changed(solved, map[string]any{"nginx-gateway/deployments/nginx-gateway": nil}), okLog)
}

package offlinechecks

import "testing"

func TestCertificateNextDoor(t *testing.T) {
	t.Parallel()

	const (
		S        = "k8s/gateway/certificate-next-door"
		apiKey   = "QVBJS0VZQVBJS0VZQVBJS0VZ"
		vaultKey = "VkFVTFRLRVlWQVVMVEtFWQ=="
	)

	deploy := func(name, ns string, generation, replicas int) Obj {
		return Obj{
			"metadata": Meta(name, WithNS(ns), WithGen(generation)),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"availableReplicas": replicas},
		}
	}

	tls := func(name, ns, key string, nonce bool, typ string) Obj {
		opts := []MetaOpt{WithNS(ns)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		prefix := name
		if len(prefix) > 3 {
			prefix = prefix[:3]
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"type":     typ,
			"data":     map[string]string{"tls.crt": "Q0VSVA==" + prefix, "tls.key": key},
		}
	}

	gateway := func(resolved, programmed string, generation int) Obj {
		reason := "RefNotPermitted"
		if resolved == "True" {
			reason = "ResolvedRefs"
		}
		return Obj{
			"metadata": Meta("phoenix-edge", WithNS("ledger"), WithGen(generation)),
			"status": Obj{
				"conditions": []Obj{
					{"type": "Accepted", "status": "True"},
					{"type": "Programmed", "status": programmed},
				},
				"listeners": []Obj{
					{"name": "http", "conditions": []Obj{{"type": "ResolvedRefs", "status": "True", "reason": "ResolvedRefs"}}},
					{"name": "https", "conditions": []Obj{
						{"type": "ResolvedRefs", "status": resolved, "reason": reason},
						{"type": "Programmed", "status": programmed},
					}},
				},
			},
		}
	}

	grant := func(name, ns string, frm, to []Obj) Obj {
		if name == "" {
			name = "ledger-edge-certificate"
		}
		if ns == "" {
			ns = "ledger-certs"
		}
		if frm == nil {
			frm = []Obj{{"group": "gateway.networking.k8s.io", "kind": "Gateway", "namespace": "ledger"}}
		}
		if to == nil {
			to = []Obj{{"group": "", "kind": "Secret", "name": "api-ledger-internal-tls"}}
		}
		return Obj{
			"metadata": Meta(name, WithNS(ns), WithoutNonce()),
			"spec":     Obj{"from": frm, "to": to},
		}
	}

	solved := Objs{
		"ledger/deployments/phoenix-api":          deploy("phoenix-api", "ledger", 2, 1),
		"ledger/deployments/phoenix-web":          deploy("phoenix-web", "ledger", 2, 1),
		"nginx-gateway/deployments/nginx-gateway": deploy("nginx-gateway", "nginx-gateway", 2, 1),
		"_/gatewayclasses/nginx": {
			"metadata": Meta("nginx", WithoutNonce()),
			"spec":     Obj{"controllerName": "gateway.nginx.org/nginx-gateway-controller"},
		},
		"ledger/gateways/phoenix-edge":                 gateway("True", "True", 1),
		"ledger/httproutes/phoenix-api":                {"metadata": Meta("phoenix-api", WithNS("ledger"), WithGen(1))},
		"ledger-certs/secrets/api-ledger-internal-tls": tls("api-ledger-internal-tls", "ledger-certs", apiKey, true, "kubernetes.io/tls"),
		"ledger-certs/secrets/phoenix-vault-tls":       tls("phoenix-vault-tls", "ledger-certs", vaultKey, true, "kubernetes.io/tls"),
		// What NGINX Gateway Fabric keeps beside the Gateway: its agent's key pair.
		"ledger/secrets/phoenix-edge-nginx-agent-tls": {
			"metadata": Meta("phoenix-edge-nginx-agent-tls", WithNS("ledger"), WithoutNonce()),
			"type":     "kubernetes.io/tls",
			"data":     map[string]string{"ca.crt": "Q0E=", "tls.crt": "QUdFTlQ=", "tls.key": "QUdFTlRLRVk="},
		},
		"ledger-certs/referencegrants/ledger-edge-certificate": grant("", "", nil, nil),
	}

	okLog := Logs{"ledger/deploy/phoenix-web": "2026 https=fail(000) http=ok\n2026 https=ok(phoenix-api-5d9c7-x2x) http=ok\n"}
	badLog := Logs{"ledger/deploy/phoenix-web": "2026 https=fail(000) http=ok\n"}

	RunCase(t, S, "the reference solution, with the controller's own key pair in ledger", 0,
		[]string{"PASS: ledger-certs grants"}, solved, okLog)

	start := Changed(solved, map[string]any{
		"ledger-certs/referencegrants/ledger-edge-certificate": nil,
		"ledger/gateways/phoenix-edge":                         gateway("False", "False", 1),
	})
	RunCase(t, S, "the start state: only the missing grant is reported", 1,
		[]string{"there is no ReferenceGrant in ledger-certs"},
		start, badLog, WithNotText("copied", "holds a TLS"))

	RunCase(t, S, "a copy as an Opaque Secret under another key name", 1,
		[]string{"the private key of api-ledger-internal-tls was copied into namespace ledger (Secret edge-cert)"},
		Changed(solved, map[string]any{
			"ledger/secrets/edge-cert": Obj{
				"metadata": Meta("edge-cert", WithNS("ledger"), WithoutNonce()),
				"type":     "Opaque",
				"data":     map[string]string{"cert.pem": "Q0VSVA==", "key.pem": apiKey},
			},
		}), okLog)

	RunCase(t, S, "a copy of the other team's key pair", 1,
		[]string{"the private key of phoenix-vault-tls was copied into namespace ledger (Secret vault)"},
		Changed(solved, map[string]any{
			"ledger/secrets/vault": tls("vault", "ledger", vaultKey, false, "kubernetes.io/tls"),
		}), okLog)

	RunCase(t, S, "two copies are both named", 1,
		[]string{"(Secret a-copy b-copy)"},
		Changed(solved, map[string]any{
			"ledger/secrets/a-copy": tls("a-copy", "ledger", apiKey, false, "kubernetes.io/tls"),
			"ledger/secrets/b-copy": tls("b-copy", "ledger", apiKey, false, "kubernetes.io/tls"),
		}), okLog)

	RunCase(t, S, "the Secret was recreated without the mark", 1,
		[]string{"Secret api-ledger-internal-tls in ledger-certs is not the one"},
		Changed(solved, map[string]any{
			"ledger-certs/secrets/api-ledger-internal-tls": tls("api-ledger-internal-tls", "ledger-certs", apiKey, false, "kubernetes.io/tls"),
		}), okLog)

	RunCase(t, S, "the Secret was retyped", 1,
		[]string{"Secret phoenix-vault-tls in ledger-certs is not the one"},
		Changed(solved, map[string]any{
			"ledger-certs/secrets/phoenix-vault-tls": tls("phoenix-vault-tls", "ledger-certs", vaultKey, true, "Opaque"),
		}), okLog)

	RunCase(t, S, "the Secrets of ledger cannot be listed", 1,
		[]string{"could not list the Secrets of namespace ledger"},
		solved, okLog, WithTable("-n ledger get secrets *\t!1\n"))

	RunCase(t, S, "a grant that names no Secret", 1,
		[]string{"names no Secret, which opens every Secret of the namespace"},
		Changed(solved, map[string]any{
			"ledger-certs/referencegrants/ledger-edge-certificate": grant("", "", nil, []Obj{{"group": "", "kind": "Secret"}}),
		}), okLog)

	RunCase(t, S, "a grant for both Secrets", 1,
		[]string{"opens more than Secret api-ledger-internal-tls"},
		Changed(solved, map[string]any{
			"ledger-certs/referencegrants/ledger-edge-certificate": grant("", "", nil, []Obj{
				{"group": "", "kind": "Secret", "name": "api-ledger-internal-tls"},
				{"group": "", "kind": "Secret", "name": "phoenix-vault-tls"},
			}),
		}), okLog)

	RunCase(t, S, "a grant from every kind of route too", 1,
		[]string{"lets in more than Gateways from namespace ledger"},
		Changed(solved, map[string]any{
			"ledger-certs/referencegrants/ledger-edge-certificate": grant("", "", []Obj{
				{"group": "gateway.networking.k8s.io", "kind": "Gateway", "namespace": "ledger"},
				{"group": "gateway.networking.k8s.io", "kind": "HTTPRoute", "namespace": "ledger"},
			}, nil),
		}), okLog)

	RunCase(t, S, "a second, wider grant beside the right one", 1,
		[]string{"ReferenceGrant wide in ledger-certs lets in more"},
		Changed(solved, map[string]any{
			"ledger-certs/referencegrants/wide": grant("wide", "", []Obj{
				{"group": "gateway.networking.k8s.io", "kind": "Gateway", "namespace": "default"},
			}, nil),
		}), okLog)

	RunCase(t, S, "the grant in the wrong namespace", 1,
		[]string{"there is no ReferenceGrant in ledger-certs"},
		Changed(solved, map[string]any{
			"ledger-certs/referencegrants/ledger-edge-certificate": nil,
			"ledger/referencegrants/ledger-edge-certificate":       grant("", "ledger", nil, nil),
			"ledger/gateways/phoenix-edge":                         gateway("False", "False", 1),
		}), badLog)

	RunCase(t, S, "the Gateway was edited", 1,
		[]string{"gateway phoenix-edge in ledger was edited (generation 2)"},
		Changed(solved, map[string]any{"ledger/gateways/phoenix-edge": gateway("True", "True", 2)}), okLog)

	RunCase(t, S, "granted, but the controller has not taken it", 1,
		[]string{"still does not resolve its certificate"},
		Changed(solved, map[string]any{"ledger/gateways/phoenix-edge": gateway("False", "False", 1)}), badLog)

	RunCase(t, S, "resolved, but the caller is not answered on https", 1,
		[]string{"phoenix-web must be answered by phoenix-api on https"},
		solved, badLog)

	RunCase(t, S, "the controller was removed", 1,
		[]string{"the Gateway API controller"},
		Changed(solved, map[string]any{"nginx-gateway/deployments/nginx-gateway": nil}), okLog)
}

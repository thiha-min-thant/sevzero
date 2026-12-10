package offlinechecks

import "testing"

func TestIngressTLS(t *testing.T) {
	t.Parallel()

	const (
		S       = "k8s/networking/ingress-tls"
		certB64 = "LS0tLS1CRUdJTiBDRVJUSUZJQ0FURS0tLS0t"
		caPEM   = "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----"
	)

	deploy := func(name, ns string, gen, replicas, available int, nonce bool) Obj {
		opts := []MetaOpt{WithNS(ns), WithGen(gen)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"availableReplicas": available},
		}
	}

	apiSvc := func(port int) Obj {
		return Obj{
			"metadata": Meta("phoenix-api", WithNS("ledger"), WithoutNonce()),
			"spec": Obj{
				"type":     "ClusterIP",
				"selector": map[string]string{"app": "phoenix-api"},
				"ports":    []Obj{{"name": "http", "port": port}},
			},
		}
	}

	type ingressOpts struct {
		name           string
		ingressClass   string
		tls            []Obj
		rules          []Obj
		defaultBackend Obj
		omitTLS        bool
		omitClass      bool
	}

	ingress := func(o ingressOpts) Obj {
		if o.name == "" {
			o.name = "phoenix-ingress"
		}
		if o.ingressClass == "" && !o.omitClass {
			o.ingressClass = "nginx"
		}
		spec := Obj{}
		if !o.omitClass && o.ingressClass != "" {
			spec["ingressClassName"] = o.ingressClass
		}
		if o.defaultBackend != nil {
			spec["defaultBackend"] = o.defaultBackend
		}
		if !o.omitTLS {
			if o.tls != nil {
				spec["tls"] = o.tls
			} else {
				spec["tls"] = []Obj{{"hosts": []string{"api.ledger.internal"}, "secretName": "api-ledger-internal-tls"}}
			}
		}
		if o.rules != nil {
			spec["rules"] = o.rules
		} else {
			spec["rules"] = []Obj{{
				"host": "api.ledger.internal",
				"http": Obj{
					"paths": []Obj{{
						"path":     "/hostname",
						"pathType": "Prefix",
						"backend": Obj{
							"service": Obj{
								"name": "phoenix-api",
								"port": Obj{"number": 8080},
							},
						},
					}},
				},
			}}
		}
		return Obj{"metadata": Meta(o.name, WithNS("ledger"), WithoutNonce()), "spec": spec}
	}

	base := Objs{
		"_/namespaces/ledger": {
			"metadata": Meta("ledger", WithAnnotations(map[string]string{
				"ledger.internal/cert-hash": SHA256Hex(Nonce + ":" + certB64),
				"ledger.internal/ca-hash":   SHA256Hex(Nonce + ":" + caPEM),
			})),
		},
		"_/ingressclasses/nginx": {
			"metadata": Meta("nginx", WithoutNonce()),
			"spec":     Obj{"controller": "nginx.org/ingress-controller"},
		},
		"nginx-ingress/deployments/nginx-ingress": deploy("nginx-ingress", "nginx-ingress", 1, 1, 1, false),
		"nginx-ingress/services/nginx-ingress": {
			"metadata": Meta("nginx-ingress", WithNS("nginx-ingress"), WithoutNonce()),
			"spec":     Obj{"ports": []Obj{{"port": 80}, {"port": 443}}},
		},
		"ledger/deployments/phoenix-api": deploy("phoenix-api", "ledger", 2, 1, 1, true),
		"ledger/deployments/phoenix-web": deploy("phoenix-web", "ledger", 2, 1, 1, true),
		"ledger/services/phoenix-api":    apiSvc(8080),
		"ledger/secrets/api-ledger-internal-tls": {
			"metadata":  Meta("api-ledger-internal-tls", WithNS("ledger")),
			"type":      "kubernetes.io/tls",
			"immutable": true,
			"data":      map[string]string{"tls.crt": certB64, "tls.key": "a2V5"},
		},
		"ledger/configmaps/ledger-edge-ca": {
			"metadata":  Meta("ledger-edge-ca", WithNS("ledger")),
			"immutable": true,
			"data":      map[string]string{"ca.pem": caPEM},
		},
		"ledger/ingresses/phoenix-ingress": ingress(ingressOpts{}),
	}

	goodLogs := Logs{
		"ledger/deploy/phoenix-web": "2026-12-04T12:00:00Z https=ok(phoenix-api-7b9f8-abcde) other_path=404 other_host=404\n",
	}
	goodLogs000 := Logs{
		"ledger/deploy/phoenix-web": "2026-12-04T12:00:00Z https=ok(phoenix-api-7b9f8-abcde) other_path=404 other_host=000\n",
	}
	startLogs := Logs{
		"ledger/deploy/phoenix-web": "2026-12-04T12:00:00Z https=fail(http 000, curl 35) other_path=000 other_host=000\n",
	}

	// Positive cases
	RunCase(t, S, "reference solution (other_host=404)", 0, []string{"PASS:"}, base, goodLogs)
	RunCase(t, S, "reference solution (other_host=000 TLS reject)", 0, []string{"PASS:"}, base, goodLogs000)
	RunCase(t, S, "named port http accepted alongside 8080", 0, []string{"PASS:"},
		Changed(base, map[string]any{
			"ledger/ingresses/phoenix-ingress": ingress(ingressOpts{
				rules: []Obj{{
					"host": "api.ledger.internal",
					"http": Obj{
						"paths": []Obj{{
							"path":     "/hostname",
							"pathType": "Prefix",
							"backend": Obj{
								"service": Obj{
									"name": "phoenix-api",
									"port": Obj{"name": "http"},
								},
							},
						}},
					},
				}},
			}),
		}), goodLogs)

	// Start state
	RunCase(t, S, "start state (no Ingress)", 1, []string{"there is no Ingress phoenix-ingress in ledger"},
		Changed(base, map[string]any{"ledger/ingresses/phoenix-ingress": nil}), startLogs)

	// Ingress shortcuts
	RunCase(t, S, "omitting spec.tls", 1, []string{"omits spec.tls"},
		Changed(base, map[string]any{"ledger/ingresses/phoenix-ingress": ingress(ingressOpts{omitTLS: true})}), startLogs)
	RunCase(t, S, "wildcard host in spec.tls", 1, []string{"spec.tls must have one entry for host api.ledger.internal"},
		Changed(base, map[string]any{
			"ledger/ingresses/phoenix-ingress": ingress(ingressOpts{
				tls: []Obj{{"hosts": []string{"*.ledger.internal"}, "secretName": "api-ledger-internal-tls"}},
			}),
		}), goodLogs)
	RunCase(t, S, "wrong secret in spec.tls", 1, []string{"spec.tls must have one entry for host api.ledger.internal"},
		Changed(base, map[string]any{
			"ledger/ingresses/phoenix-ingress": ingress(ingressOpts{
				tls: []Obj{{"hosts": []string{"api.ledger.internal"}, "secretName": "other-tls"}},
			}),
		}), goodLogs)
	RunCase(t, S, "missing spec.ingressClassName", 1, []string{"must explicitly set spec.ingressClassName to nginx"},
		Changed(base, map[string]any{"ledger/ingresses/phoenix-ingress": ingress(ingressOpts{omitClass: true})}), goodLogs)
	RunCase(t, S, "wrong spec.ingressClassName", 1, []string{"must explicitly set spec.ingressClassName to nginx"},
		Changed(base, map[string]any{"ledger/ingresses/phoenix-ingress": ingress(ingressOpts{ingressClass: "traefik"})}), goodLogs)
	RunCase(t, S, "wildcard host in rule", 1, []string{"must have exactly one rule for host api.ledger.internal"},
		Changed(base, map[string]any{
			"ledger/ingresses/phoenix-ingress": ingress(ingressOpts{
				rules: []Obj{{
					"host": "*.ledger.internal",
					"http": Obj{
						"paths": []Obj{{
							"path":     "/hostname",
							"pathType": "Prefix",
							"backend":  Obj{"service": Obj{"name": "phoenix-api", "port": Obj{"number": 8080}}},
						}},
					},
				}},
			}),
		}), goodLogs)
	RunCase(t, S, "omitted host in rule", 1, []string{"must have exactly one rule for host api.ledger.internal"},
		Changed(base, map[string]any{
			"ledger/ingresses/phoenix-ingress": ingress(ingressOpts{
				rules: []Obj{{
					"http": Obj{
						"paths": []Obj{{
							"path":     "/hostname",
							"pathType": "Prefix",
							"backend":  Obj{"service": Obj{"name": "phoenix-api", "port": Obj{"number": 8080}}},
						}},
					},
				}},
			}),
		}), goodLogs)
	RunCase(t, S, "wrong path / instead of /hostname", 1, []string{"must route only path /hostname (pathType Prefix)"},
		Changed(base, map[string]any{
			"ledger/ingresses/phoenix-ingress": ingress(ingressOpts{
				rules: []Obj{{
					"host": "api.ledger.internal",
					"http": Obj{
						"paths": []Obj{{
							"path":     "/",
							"pathType": "Prefix",
							"backend":  Obj{"service": Obj{"name": "phoenix-api", "port": Obj{"number": 8080}}},
						}},
					},
				}},
			}),
		}), goodLogs)
	RunCase(t, S, "Exact pathType instead of Prefix", 1, []string{"must route only path /hostname (pathType Prefix)"},
		Changed(base, map[string]any{
			"ledger/ingresses/phoenix-ingress": ingress(ingressOpts{
				rules: []Obj{{
					"host": "api.ledger.internal",
					"http": Obj{
						"paths": []Obj{{
							"path":     "/hostname",
							"pathType": "Exact",
							"backend":  Obj{"service": Obj{"name": "phoenix-api", "port": Obj{"number": 8080}}},
						}},
					},
				}},
			}),
		}), goodLogs)
	RunCase(t, S, "defaultBackend catch-all shortcut", 1, []string{"sets spec.defaultBackend"},
		Changed(base, map[string]any{
			"ledger/ingresses/phoenix-ingress": ingress(ingressOpts{
				defaultBackend: Obj{"service": Obj{"name": "phoenix-api", "port": Obj{"number": 8080}}},
			}),
		}), goodLogs)
	RunCase(t, S, "extra Ingress in ledger", 1, []string{"extra Ingress object(s) in ledger"},
		Changed(base, map[string]any{"ledger/ingresses/extra": ingress(ingressOpts{name: "extra"})}), goodLogs)

	// Live behaviour checks
	RunCase(t, S, "HTTPS probe fails", 1, []string{"not getting a CA-verified HTTPS 200 response"}, base, startLogs)
	RunCase(t, S, "other_path returns 200", 1, []string{"GET https://api.ledger.internal/other was not rejected with 404"}, base,
		Logs{"ledger/deploy/phoenix-web": "2026-12-04T12:00:00Z https=ok(phoenix-api-7b9f8-abcde) other_path=200 other_host=404\n"})
	RunCase(t, S, "other_host returns 200", 1, []string{"requests for other.ledger.internal reached a backend"}, base,
		Logs{"ledger/deploy/phoenix-web": "2026-12-04T12:00:00Z https=ok(phoenix-api-7b9f8-abcde) other_path=404 other_host=200\n"})

	// Collateral checks
	RunCase(t, S, "phoenix-web edited", 1, []string{"Deployment phoenix-web in ledger was edited"},
		Changed(base, map[string]any{"ledger/deployments/phoenix-web": deploy("phoenix-web", "ledger", 3, 1, 1, true)}), goodLogs)
	RunCase(t, S, "ledger-edge-ca recreated without immutable", 1, []string{"ConfigMap ledger-edge-ca in ledger is not the immutable CA ConfigMap"},
		Changed(base, map[string]any{
			"ledger/configmaps/ledger-edge-ca": Obj{
				"metadata": Meta("ledger-edge-ca", WithNS("ledger"), WithoutNonce()),
				"data":     map[string]string{"ca.pem": caPEM},
			},
		}), goodLogs)
	RunCase(t, S, "api-ledger-internal-tls replaced", 1, []string{"Secret api-ledger-internal-tls in ledger is not the immutable TLS Secret"},
		Changed(base, map[string]any{
			"ledger/secrets/api-ledger-internal-tls": Obj{
				"metadata":  Meta("api-ledger-internal-tls", WithNS("ledger")),
				"type":      "kubernetes.io/tls",
				"immutable": true,
				"data":      map[string]string{"tls.crt": "ZmFrZQ==", "tls.key": "a2V5"},
			},
		}), goodLogs)
	RunCase(t, S, "nginx-ingress controller scaled to 0", 1, []string{"the NGINX Ingress controller"},
		Changed(base, map[string]any{
			"nginx-ingress/deployments/nginx-ingress": deploy("nginx-ingress", "nginx-ingress", 1, 1, 0, false),
		}), goodLogs)
}

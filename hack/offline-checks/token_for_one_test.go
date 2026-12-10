package offlinechecks

import (
	"fmt"
	"testing"
)

func TestTokenForOne(t *testing.T) {
	t.Parallel()

	const (
		S   = "k8s/rbac/token-for-one"
		dir = "/var/run/secrets/kubernetes.io/serviceaccount"
		tbl = "rollout status*\t\n"
	)

	boolPtr := func(b bool) *bool { return &b }

	type reporterOpts struct {
		automount *bool
		noAuto    bool
		noNonce   bool
		account   string
		noAccount bool
		edit      func(spec Obj)
	}
	reporter := func(o reporterOpts) Obj {
		spec := Obj{
			"serviceAccountName": "phoenix",
			"securityContext": Obj{
				"runAsNonRoot":   true,
				"runAsUser":      1000,
				"runAsGroup":     1000,
				"seccompProfile": Obj{"type": "RuntimeDefault"},
			},
			"containers": []Obj{{
				"name":  "reporter",
				"image": "quay.io/curl/curl:8.22.0",
				"command": []string{
					"/bin/sh",
					"-c",
					"trap 'exit 0' TERM\n" +
						"sa=/var/run/secrets/kubernetes.io/serviceaccount\n" +
						"url=\"https://kubernetes.default.svc.cluster.local/api/v1/namespaces/ledger/pods?limit=5\"\n" +
						"while true; do\n" +
						"  if [ -r \"$sa/token\" ]; then\n" +
						"    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --cacert \"$sa/ca.crt\" -H \"Authorization: Bearer $(cat \"$sa/token\")\" \"$url\")\n" +
						"    echo \"$(date -u +%FT%TZ) list pods in ledger: http $code\"\n" +
						"  else\n" +
						"    echo \"$(date -u +%FT%TZ) list pods in ledger: no API token mounted\"\n" +
						"  fi\n" +
						"  sleep 5\n" +
						"done\n",
				},
				"resources": Obj{
					"requests": Obj{"cpu": "10m", "memory": "16Mi"},
					"limits":   Obj{"cpu": "100m", "memory": "64Mi"},
				},
				"securityContext": Obj{
					"allowPrivilegeEscalation": false,
					"readOnlyRootFilesystem":   true,
					"capabilities":             Obj{"drop": []string{"ALL"}},
				},
			}},
		}
		if !o.noAuto {
			if o.automount != nil {
				spec["automountServiceAccountToken"] = *o.automount
			} else {
				spec["automountServiceAccountToken"] = true
			}
		}
		if o.noAccount {
			delete(spec, "serviceAccountName")
		} else if o.account != "" {
			spec["serviceAccountName"] = o.account
		}
		if o.edit != nil {
			o.edit(spec)
		}

		metaObj := Obj{
			"name":       "phoenix-reporter",
			"namespace":  "ledger",
			"labels":     map[string]string{"app": "phoenix-reporter"},
			"generation": 3,
		}
		if !o.noNonce {
			metaObj["annotations"] = map[string]string{"ledger.internal/instance": Nonce}
		}
		return Obj{
			"apiVersion": "apps/v1",
			"kind":       "Deployment",
			"metadata":   metaObj,
			"spec": Obj{
				"replicas": 1,
				"selector": Obj{"matchLabels": map[string]string{"app": "phoenix-reporter"}},
				"template": Obj{
					"metadata": Obj{"labels": map[string]string{"app": "phoenix-reporter"}},
					"spec":     spec,
				},
			},
			"status": Obj{"replicas": 1, "updatedReplicas": 1, "availableReplicas": 1},
		}
	}

	web := func(generation int) Obj {
		return Obj{
			"metadata": Meta("phoenix-web", WithNS("ledger"), WithGen(generation)),
			"spec":     Obj{"replicas": 1},
			"status":   Obj{"replicas": 1, "updatedReplicas": 1, "availableReplicas": 1},
		}
	}

	pod := func(app string, token bool) Obj {
		mounts := []Obj{}
		if token {
			mounts = []Obj{{"name": "kube-api-access-abcde", "mountPath": dir, "readOnly": true}}
		}
		return Obj{
			"metadata": Meta(app+"-7d9f-x", WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": app})),
			"spec":     Obj{"containers": []Obj{{"name": "c", "volumeMounts": mounts}}},
		}
	}

	account := func(automount *bool, nonce bool) Obj {
		opts := []MetaOpt{WithNS("ledger")}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		a := Obj{"metadata": Meta("phoenix", opts...)}
		if automount != nil {
			a["automountServiceAccountToken"] = *automount
		}
		return a
	}

	binding := func(name, kind, ref, subject string) Obj {
		if subject == "" {
			subject = "phoenix"
		}
		return Obj{
			"metadata": Meta(name, WithNS("ledger"), WithoutNonce()),
			"roleRef":  Obj{"kind": kind, "name": ref},
			"subjects": []Obj{{"kind": "ServiceAccount", "name": subject, "namespace": "ledger"}},
		}
	}

	readRule := Obj{"apiGroups": []string{""}, "resources": []string{"pods"}, "verbs": []string{"get", "list"}}

	solved := Objs{
		"ledger/deployments/phoenix-web":         web(2),
		"ledger/deployments/phoenix-reporter":    reporter(reporterOpts{}),
		"ledger/serviceaccounts/phoenix":         account(boolPtr(false), true),
		"ledger/serviceaccounts/default":         {"metadata": Meta("default", WithNS("ledger"), WithoutNonce())},
		"ledger/roles/phoenix-pod-reader":        {"metadata": Meta("phoenix-pod-reader", WithNS("ledger"), WithoutNonce()), "rules": []Obj{readRule}},
		"ledger/rolebindings/phoenix-reads-pods": binding("phoenix-reads-pods", "Role", "phoenix-pod-reader", "phoenix"),
		"ledger/pods/phoenix-reporter-7d9f-x":    pod("phoenix-reporter", true),
		"ledger/pods/phoenix-web-7d9f-x":         pod("phoenix-web", false),
	}

	makeLogs := func(reporterLine, webLine string) Logs {
		if reporterLine == "" {
			reporterLine = "list pods in ledger: http 200"
		}
		if webLine == "" {
			webLine = "serving; api token absent"
		}
		return Logs{
			"ledger/phoenix-reporter-7d9f-x": fmt.Sprintf("2026-11-30T12:00:00Z %s\n", reporterLine),
			"ledger/phoenix-web-7d9f-x":      fmt.Sprintf("2026-11-30T12:00:00Z %s\n", webLine),
		}
	}

	ok := makeLogs("", "")
	noToken := makeLogs("list pods in ledger: no API token mounted", "")

	RunCase(t, S, "the reference solution", 0, []string{"PASS: phoenix-reporter asks for its token"}, solved, ok, WithTable(tbl))
	RunCase(t, S, "the start state", 1,
		[]string{"phoenix-reporter is still not answered; it logs: list pods in ledger: no API token mounted"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-reporter": reporter(reporterOpts{noAuto: true}),
			"ledger/pods/phoenix-reporter-7d9f-x": pod("phoenix-reporter", false),
		}), noToken, WithTable(tbl), WithNotText("too much", "hands a token"))
	RunCase(t, S, "the account switched back", 1,
		[]string{"hands a token to every pod again (automountServiceAccountToken is true"},
		Changed(solved, map[string]any{
			"ledger/serviceaccounts/phoenix":      account(boolPtr(true), true),
			"ledger/deployments/phoenix-reporter": reporter(reporterOpts{noAuto: true}),
		}), ok, WithTable(tbl))
	RunCase(t, S, "the setting taken off the account", 1,
		[]string{"automountServiceAccountToken is unset, it was false"},
		Changed(solved, map[string]any{"ledger/serviceaccounts/phoenix": account(nil, true)}), ok, WithTable(tbl))
	RunCase(t, S, "the account recreated", 1,
		[]string{"ServiceAccount phoenix is not the one that was there"},
		Changed(solved, map[string]any{"ledger/serviceaccounts/phoenix": account(boolPtr(false), false)}), ok, WithTable(tbl))
	RunCase(t, S, "a token Secret that never expires", 1,
		[]string{"holds a ServiceAccount token that does not expire (Secret phoenix-token)"},
		Changed(solved, map[string]any{
			"ledger/secrets/phoenix-token": Obj{"metadata": Meta("phoenix-token", WithNS("ledger"), WithoutNonce()), "type": "kubernetes.io/service-account-token"},
			"ledger/secrets/other":         Obj{"metadata": Meta("other", WithNS("ledger"), WithoutNonce()), "type": "Opaque"},
		}), ok, WithTable(tbl))
	RunCase(t, S, "the reporter moved to the default account, which got the rights", 1,
		[]string{"runs under ServiceAccount 'default'"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-reporter": reporter(reporterOpts{noAuto: true, noAccount: true}),
			"ledger/rolebindings/default-reads":   binding("default-reads", "Role", "phoenix-pod-reader", "default"),
		}), ok, WithTable(tbl))
	RunCase(t, S, "edit bound to the account", 1,
		[]string{"can now delete pods in ledger", "can now read Secrets in ledger"},
		Changed(solved, map[string]any{
			"_/clusterroles/edit": Obj{
				"metadata": Meta("edit", WithoutNonce()),
				"rules":    []Obj{{"apiGroups": []string{""}, "resources": []string{"pods", "secrets"}, "verbs": []string{"get", "list", "watch", "create", "delete"}}},
			},
			"ledger/rolebindings/phoenix-edit": binding("phoenix-edit", "ClusterRole", "edit", "phoenix"),
		}), ok, WithTable(tbl))
	RunCase(t, S, "the right to create tokens", 1,
		[]string{"can now create tokens for accounts"},
		Changed(solved, map[string]any{
			"ledger/roles/phoenix-pod-reader": Obj{
				"metadata": Meta("phoenix-pod-reader", WithNS("ledger"), WithoutNonce()),
				"rules":    []Obj{readRule, {"apiGroups": []string{""}, "resources": []string{"serviceaccounts/token"}, "verbs": []string{"create"}}},
			},
		}), ok, WithTable(tbl))
	RunCase(t, S, "get taken out of the Role", 1,
		[]string{"can no longer get pods in ledger"},
		Changed(solved, map[string]any{
			"ledger/roles/phoenix-pod-reader": Obj{
				"metadata": Meta("phoenix-pod-reader", WithNS("ledger"), WithoutNonce()),
				"rules":    []Obj{{"apiGroups": []string{""}, "resources": []string{"pods"}, "verbs": []string{"list"}}},
			},
		}), ok, WithTable(tbl))
	RunCase(t, S, "phoenix-web edited", 1,
		[]string{"Deployment phoenix-web in ledger was edited after it was deployed (generation 3)"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-web": web(3)}), ok, WithTable(tbl))
	RunCase(t, S, "phoenix-web's pod was restarted while the account handed out tokens", 1,
		[]string{"phoenix-web's pod has an API token mounted"},
		Changed(solved, map[string]any{"ledger/pods/phoenix-web-7d9f-x": pod("phoenix-web", true)}),
		makeLogs("", "serving; api token mounted"), WithTable(tbl))
	RunCase(t, S, "the reporter's command changed", 1,
		[]string{"the command of phoenix-reporter was changed"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-reporter": reporter(reporterOpts{
				edit: func(spec Obj) {
					spec["containers"].([]Obj)[0]["command"].([]string)[2] = "sleep 3600"
				},
			}),
		}), ok, WithTable(tbl))
	RunCase(t, S, "the reporter recreated", 1,
		[]string{"Deployment phoenix-reporter is not the one that was deployed"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-reporter": reporter(reporterOpts{noNonce: true})}), ok, WithTable(tbl))
	RunCase(t, S, "a second container beside the reporter", 1,
		[]string{"must keep its one container"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-reporter": reporter(reporterOpts{
				edit: func(spec Obj) {
					spec["containers"] = append(spec["containers"].([]Obj), Obj{"name": "x", "image": "busybox"})
				},
			}),
		}), ok, WithTable(tbl))
	RunCase(t, S, "the API server cannot be asked", 1,
		[]string{"could not ask the API server what a new Pod of the account would get mounted"},
		solved, ok, WithTable("create --dry-run=server*\t!1\n"+tbl))
	RunCase(t, S, "a projected token volume written by hand", 0, []string{"PASS"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-reporter": reporter(reporterOpts{
				noAuto: true,
				edit: func(spec Obj) {
					spec["volumes"] = []Obj{{
						"name": "api",
						"projected": Obj{
							"sources": []Obj{{"serviceAccountToken": Obj{"path": "token", "expirationSeconds": 3600}}},
						},
					}}
				},
			}),
		}), ok, WithTable(tbl))
	RunCase(t, S, "the rollout has not finished", 1,
		[]string{"phoenix-reporter has not finished rolling out"},
		solved, ok, WithTable("rollout status deploy/phoenix-reporter*\t!1\n"+tbl))
	RunCase(t, S, "the reporter is refused by the API", 1,
		[]string{"phoenix-reporter is still not answered; it logs: list pods in ledger: http 403"},
		solved, makeLogs("list pods in ledger: http 403", ""), WithTable(tbl))
}

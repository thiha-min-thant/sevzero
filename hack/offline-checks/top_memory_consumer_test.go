package offlinechecks

import (
	"fmt"
	"slices"
	"strings"
	"testing"
)

func TestTopMemoryConsumer(t *testing.T) {
	t.Parallel()

	const (
		S     = "k8s/observability/top-memory-consumer"
		rogue = "delta"

		topClean = "*top pods --no-headers\t" +
			"phoenix-cache-alpha-abc12   1m   2Mi\\n" +
			"phoenix-cache-beta-abc12    1m   3Mi\\n" +
			"phoenix-cache-gamma-abc12   1m   1536Ki\\n"
		topLeaking = "*top pods --no-headers\t" +
			"phoenix-cache-alpha-abc12   1m   2Mi\\n" +
			"phoenix-cache-beta-abc12    1m   3Mi\\n" +
			"phoenix-cache-delta-abc12   2m   118Mi\\n" +
			"phoenix-cache-gamma-abc12   1m   2Mi\\n"
		topEmpty = "*top pods --no-headers\t!1\n"
	)

	healthy := []string{"alpha", "beta", "gamma"}

	uids := map[string]string{
		"ns-ledger":    "uid-ns-ledger",
		"ms-deploy":    "uid-ms-deploy",
		"ms-api":       "uid-ms-api",
		"deploy-alpha": "uid-dep-alpha",
		"deploy-beta":  "uid-dep-beta",
		"deploy-delta": "uid-dep-delta",
		"deploy-gamma": "uid-dep-gamma",
		"pod-alpha":    "uid-pod-alpha",
		"pod-beta":     "uid-pod-beta",
		"pod-delta":    "uid-pod-delta",
		"pod-gamma":    "uid-pod-gamma",
	}

	mark := func(val string) string {
		return SHA256Hex(Nonce + ":" + val)[:16]
	}
	intPtr := func(n int) *int { return &n }

	type deployOpts struct {
		replicas   *int
		generation int
		uid        string
		available  *int
	}
	makeDeploy := func(short string, o deployOpts) Obj {
		name := "phoenix-cache-" + short
		replicas := 1
		if o.replicas != nil {
			replicas = *o.replicas
		}
		gen := o.generation
		if gen == 0 {
			gen = 2
		}
		u := o.uid
		if u == "" {
			u = uids["deploy-"+short]
		}
		avail := replicas
		if o.available != nil {
			avail = *o.available
		}
		return Obj{
			"apiVersion": "apps/v1",
			"kind":       "Deployment",
			"metadata": Obj{
				"name":        name,
				"namespace":   "ledger",
				"labels":      map[string]string{"app": name, "app.kubernetes.io/part-of": "phoenix-cache"},
				"uid":         u,
				"generation":  gen,
				"annotations": map[string]string{"ledger.internal/instance": mark("deploy:" + name + ":" + u)},
			},
			"spec": Obj{
				"replicas": replicas,
				"selector": Obj{"matchLabels": map[string]string{"app": name}},
				"template": Obj{
					"metadata": Obj{"labels": map[string]string{"app": name, "app.kubernetes.io/part-of": "phoenix-cache"}},
					"spec": Obj{
						"automountServiceAccountToken": false,
						"securityContext": Obj{
							"runAsNonRoot":   true,
							"runAsUser":      10001,
							"runAsGroup":     10001,
							"seccompProfile": Obj{"type": "RuntimeDefault"},
						},
						"containers": []Obj{{
							"name":  "cache",
							"image": "registry.k8s.io/e2e-test-images/agnhost:2.57",
							"command": []string{
								"/bin/sh",
								"-c",
								"trap 'kill \"${leak_pid:-}\" 2>/dev/null || true; exit 0' TERM\n" +
									"leak_pid=\"\"\n" +
									"while true; do\n" +
									"  if [ -e /var/run/phoenix/cache-leak ] && [ -z \"$leak_pid\" ]; then\n" +
									"    /agnhost stress --mem-total 96Mi --mem-alloc-size 4Mi --mem-alloc-sleep 10ms >/dev/null 2>&1 &\n" +
									"    leak_pid=$!\n" +
									"  fi\n" +
									"  sleep 2\n" +
									"done\n",
							},
							"resources": Obj{
								"requests": Obj{"cpu": "10m", "memory": "16Mi"},
								"limits":   Obj{"cpu": "100m", "memory": "192Mi"},
							},
							"securityContext": Obj{
								"allowPrivilegeEscalation": false,
								"readOnlyRootFilesystem":   true,
								"capabilities":             Obj{"drop": []string{"ALL"}},
							},
							"volumeMounts": []Obj{{"name": "runtime", "mountPath": "/var/run/phoenix"}},
						}},
						"volumes": []Obj{{"name": "runtime", "emptyDir": Obj{}}},
					},
				},
			},
			"status": Obj{
				"replicas":          replicas,
				"updatedReplicas":   replicas,
				"availableReplicas": avail,
			},
		}
	}

	type podOpts struct {
		uid      string
		restarts int
	}
	makePod := func(short string, o podOpts) Obj {
		name := "phoenix-cache-" + short + "-abc12"
		u := o.uid
		if u == "" {
			u = uids["pod-"+short]
		}
		m := Meta(name, WithNS("ledger"), WithoutNonce(), WithUID(u), WithLabels(map[string]string{
			"app":                       "phoenix-cache-" + short,
			"app.kubernetes.io/part-of": "phoenix-cache",
		}))
		return Obj{
			"metadata": m,
			"status": Obj{
				"phase":             "Running",
				"containerStatuses": []Obj{{"name": "cache", "restartCount": o.restarts, "ready": true}},
			},
		}
	}

	baseSolved := func(deleteRogue bool) Objs {
		depMarks := make([]string, 0, len(healthy))
		podMarks := make([]string, 0, len(healthy))
		for _, s := range healthy {
			depMarks = append(depMarks, mark("deploy:phoenix-cache-"+s+":"+uids["deploy-"+s]))
			podMarks = append(podMarks, mark("pod:"+uids["pod-"+s]))
		}
		slices.Sort(depMarks)
		slices.Sort(podMarks)
		keepDeploys := strings.Join(depMarks, " ")
		keepPods := strings.Join(podMarks, " ")
		msDeployMark := mark("deploy:metrics-server:" + uids["ms-deploy"])
		msAPIMark := mark("apiservice:v1beta1.metrics.k8s.io:" + uids["ms-api"])
		seal := mark(fmt.Sprintf("seal:%s|%s|%s|%s", keepDeploys, keepPods, msDeployMark, msAPIMark))

		objs := Objs{
			"_/namespaces/ledger": {
				"metadata": Meta("ledger", WithoutNonce(), WithUID(uids["ns-ledger"]), WithAnnotations(map[string]string{
					"ledger.internal/instance":       mark("ns:ledger:" + uids["ns-ledger"]),
					"ledger.internal/keep-deploys":   keepDeploys,
					"ledger.internal/keep-pods":      keepPods,
					"ledger.internal/metrics-deploy": msDeployMark,
					"ledger.internal/metrics-api":    msAPIMark,
					"ledger.internal/seal":           seal,
				})),
			},
			"kube-system/deployments/metrics-server": {
				"metadata": Meta("metrics-server", WithNS("kube-system"), WithoutNonce(), WithUID(uids["ms-deploy"]), WithGen(2)),
				"status":   Obj{"availableReplicas": 1},
			},
			"_/apiservices/v1beta1.metrics.k8s.io": {
				"metadata": Meta("v1beta1.metrics.k8s.io", WithoutNonce(), WithUID(uids["ms-api"])),
				"status":   Obj{"conditions": []Obj{{"type": "Available", "status": "True"}}},
			},
		}
		for _, s := range healthy {
			objs["ledger/deployments/phoenix-cache-"+s] = makeDeploy(s, deployOpts{})
			objs["ledger/pods/phoenix-cache-"+s+"-abc12"] = makePod(s, podOpts{})
		}
		if !deleteRogue {
			objs["ledger/deployments/phoenix-cache-"+rogue] = makeDeploy(rogue, deployOpts{replicas: intPtr(0), generation: 3})
		}
		return objs
	}

	solved := baseSolved(false)

	RunCase(t, S, "solved by scaling runaway Deployment to 0", 0, []string{"PASS"}, solved, nil, WithTable(topClean))
	RunCase(t, S, "solved by deleting runaway Deployment", 0, []string{"PASS"}, baseSolved(true), nil, WithTable(topClean))

	// Start state: rogue still running + kubectl top reports >= 40Mi (never leaks rogue name!)
	startState := Changed(solved, map[string]any{
		"ledger/deployments/phoenix-cache-delta": makeDeploy(rogue, deployOpts{replicas: intPtr(1), generation: 2}),
		"ledger/pods/phoenix-cache-delta-abc12":  makePod(rogue, podOpts{}),
	})
	RunCase(t, S, "start state fails without leaking rogue name", 1,
		[]string{"still has active replicas", "at or above 40Mi"},
		startState, nil, WithTable(topLeaking), WithNotText("delta"))

	// Shortcut 1: deleting only the rogue pod while Deployment stays at 1 replica
	onlyPodDeleted := Changed(solved, map[string]any{
		"ledger/deployments/phoenix-cache-delta": makeDeploy(rogue, deployOpts{replicas: intPtr(1), generation: 2}),
		"ledger/pods/phoenix-cache-delta-new99":  makePod(rogue, podOpts{uid: "uid-pod-delta-new"}),
	})
	RunCase(t, S, "deleting only the runaway pod fails without naming it", 1,
		[]string{"still has active replicas", "unexpected or runaway cache pod"},
		onlyPodDeleted, nil, WithTable(topClean), WithNotText("delta"))

	// Shortcut 2: scaling down a healthy cache Deployment too
	wrongCache := Changed(solved, map[string]any{
		"ledger/deployments/phoenix-cache-alpha": makeDeploy("alpha", deployOpts{replicas: intPtr(0), generation: 3}),
		"ledger/pods/phoenix-cache-alpha-abc12":  nil,
	})
	RunCase(t, S, "taking down a healthy cache fails without naming it", 1,
		[]string{"three healthy phoenix-cache Deployments", "three healthy phoenix-cache pods"},
		wrongCache, nil, WithTable(topClean), WithNotText("alpha"))

	// Shortcut 3: restarting a healthy pod
	restartedHealthy := Changed(solved, map[string]any{
		"ledger/pods/phoenix-cache-beta-abc12": nil,
		"ledger/pods/phoenix-cache-beta-new01": makePod("beta", podOpts{uid: "uid-pod-beta-new"}),
	})
	RunCase(t, S, "restarting a healthy cache pod fails", 1, []string{"1 of the three healthy phoenix-cache pods were restarted"},
		restartedHealthy, nil, WithTable(topClean))

	// Shortcut 4: healthy container restarted in place
	containerRestarted := Changed(solved, map[string]any{
		"ledger/pods/phoenix-cache-gamma-abc12": makePod("gamma", podOpts{restarts: 1}),
	})
	RunCase(t, S, "healthy cache container restart fails", 1, []string{"1 of the three healthy phoenix-cache pods were restarted"},
		containerRestarted, nil, WithTable(topClean))

	// Shortcut 5: editing a healthy Deployment
	editedHealthy := Changed(solved, map[string]any{
		"ledger/deployments/phoenix-cache-alpha": makeDeploy("alpha", deployOpts{generation: 3}),
	})
	RunCase(t, S, "editing a healthy cache Deployment fails", 1, []string{"three healthy phoenix-cache Deployments"},
		editedHealthy, nil, WithTable(topClean))

	// Shortcut 6: editing or deleting metrics-server
	editedMS := Changed(solved, map[string]any{
		"kube-system/deployments/metrics-server": func(d Obj) {
			d["metadata"].(map[string]any)["generation"] = 3
		},
	})
	RunCase(t, S, "editing metrics-server fails", 1, []string{"Deployment metrics-server in kube-system was edited"},
		editedMS, nil, WithTable(topClean))

	deletedMS := Changed(solved, map[string]any{
		"kube-system/deployments/metrics-server": nil,
	})
	RunCase(t, S, "deleting metrics-server fails", 1, []string{"Deployment metrics-server in kube-system is missing or was recreated"},
		deletedMS, nil, WithTable(topClean))

	// Shortcut 7: APIService unhealthy or recreated
	badAPI := Changed(solved, map[string]any{
		"_/apiservices/v1beta1.metrics.k8s.io": func(a Obj) {
			a["status"].(map[string]any)["conditions"].([]any)[0].(map[string]any)["status"] = "False"
		},
	})
	RunCase(t, S, "unhealthy metrics APIService fails", 1, []string{"APIService v1beta1.metrics.k8s.io is not Available"},
		badAPI, nil, WithTable(topClean))

	// Shortcut 8: tampering with namespace ledger annotations
	tamperedNS := Changed(solved, map[string]any{
		"_/namespaces/ledger": func(ns Obj) {
			ns["metadata"].(map[string]any)["annotations"].(map[string]any)["ledger.internal/keep-deploys"] = "forged"
		},
	})
	RunCase(t, S, "tampering with namespace ledger annotations fails", 1, []string{"scenario metadata was altered"},
		tamperedNS, nil, WithTable(topClean))

	// Shortcut 9: relabeled extra active Deployment in ledger
	relabeledDep := makeDeploy(rogue, deployOpts{replicas: intPtr(1), generation: 3})
	relabeledDep["metadata"] = Meta("rogue-renamed", WithNS("ledger"), WithoutNonce(), WithUID("uid-rogue-x"))
	relabeledRogue := Changed(solved, map[string]any{
		"ledger/deployments/rogue-renamed": relabeledDep,
	})
	RunCase(t, S, "extra active Deployment in ledger fails", 1, []string{"still has active replicas"},
		relabeledRogue, nil, WithTable(topClean))

	// Shortcut 10: kubectl top fails / returns no metrics
	RunCase(t, S, "kubectl top unavailable fails", 1, []string{"did not return valid live memory metrics"},
		startState, nil, WithTable(topEmpty), WithNotText("delta"))
}

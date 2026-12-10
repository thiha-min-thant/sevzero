package offlinechecks

import (
	"fmt"
	"slices"
	"strings"
	"testing"
)

func TestRuntimeThreatFalco(t *testing.T) {
	t.Parallel()

	const (
		S     = "k8s/security/runtime-threat-falco"
		rogue = "delta"
	)

	healthy := []string{"alpha", "beta", "gamma"}

	uids := map[string]string{
		"ns-ledger":    "uid-ns-ledger",
		"ns-falco":     "uid-ns-falco",
		"ds-falco":     "uid-ds-falco",
		"cm-falco":     "uid-cm-falco",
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

	type deployOpts struct {
		replicas   *int
		generation int
		uid        string
		available  *int
	}
	intPtr := func(n int) *int { return &n }

	makeDeploy := func(short string, o deployOpts) Obj {
		name := "phoenix-worker-" + short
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
				"labels":      map[string]string{"app": name, "app.kubernetes.io/part-of": "phoenix-workers"},
				"uid":         u,
				"generation":  gen,
				"annotations": map[string]string{"ledger.internal/instance": mark("deploy:" + name + ":" + u)},
			},
			"spec": Obj{
				"replicas": replicas,
				"selector": Obj{"matchLabels": map[string]string{"app": name}},
				"template": Obj{
					"metadata": Obj{"labels": map[string]string{"app": name, "app.kubernetes.io/part-of": "phoenix-workers"}},
					"spec": Obj{
						"automountServiceAccountToken": false,
						"securityContext": Obj{
							"runAsNonRoot":   true,
							"runAsUser":      10001,
							"runAsGroup":     10001,
							"seccompProfile": Obj{"type": "RuntimeDefault"},
						},
						"containers": []Obj{{
							"name":  "worker",
							"image": "quay.io/curl/curl:8.22.0",
							"command": []string{
								"/bin/sh",
								"-c",
								"trap 'exit 0' TERM\n" +
									"while true; do\n" +
									"  echo \"$(date -u +%FT%TZ) batch processed\"\n" +
									"  if [ -e /var/run/phoenix/shadow-probe ]; then\n" +
									"    cat /etc/shadow >/dev/null 2>&1 || true\n" +
									"  fi\n" +
									"  sleep 3\n" +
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
		phase    string
		restarts int
		notReady bool
		deleting bool
	}
	makePod := func(short string, o podOpts) Obj {
		name := "phoenix-worker-" + short + "-abc12"
		u := o.uid
		if u == "" {
			u = uids["pod-"+short]
		}
		phase := o.phase
		if phase == "" {
			phase = "Running"
		}
		m := Meta(name, WithNS("ledger"), WithoutNonce(), WithUID(u), WithLabels(map[string]string{
			"app":                       "phoenix-worker-" + short,
			"app.kubernetes.io/part-of": "phoenix-workers",
		}))
		if o.deleting {
			m["deletionTimestamp"] = "2026-12-04T12:00:00Z"
		}
		return Obj{
			"metadata": m,
			"status": Obj{
				"phase": phase,
				"containerStatuses": []Obj{{
					"name":         "worker",
					"restartCount": o.restarts,
					"ready":        !o.notReady,
				}},
			},
		}
	}

	baseSolved := func(deleteRogue bool) Objs {
		depMarks := make([]string, 0, len(healthy))
		podMarks := make([]string, 0, len(healthy))
		for _, s := range healthy {
			depMarks = append(depMarks, mark("deploy:phoenix-worker-"+s+":"+uids["deploy-"+s]))
			podMarks = append(podMarks, mark("pod:"+uids["pod-"+s]))
		}
		slices.Sort(depMarks)
		slices.Sort(podMarks)
		keepDeploys := strings.Join(depMarks, " ")
		keepPods := strings.Join(podMarks, " ")
		falcoNSMark := mark("ns:falco:" + uids["ns-falco"])
		falcoDSMark := mark("ds:" + uids["ds-falco"])
		falcoCMMark := mark("cm:" + uids["cm-falco"])
		seal := mark(fmt.Sprintf("seal:%s|%s|%s|%s|%s", keepDeploys, keepPods, falcoNSMark, falcoDSMark, falcoCMMark))

		cm := Obj{
			"apiVersion": "v1",
			"kind":       "ConfigMap",
			"metadata": Obj{
				"name":        "falco-rules",
				"namespace":   "falco",
				"uid":         uids["cm-falco"],
				"annotations": map[string]string{"ledger.internal/instance": falcoCMMark},
			},
			"data": Obj{
				"ledger_rules.yaml": "- rule: Ledger Shadow Access\n" +
					"  desc: Detect any attempt to open /etc/shadow inside namespace ledger\n" +
					"  condition: >\n" +
					"    evt.type in (open, openat, openat2) and container.id != host and\n" +
					"    fd.name = /etc/shadow and k8s.ns.name = ledger\n" +
					"  output: >\n" +
					"    Ledger shadow access (pod=%k8s.pod.name ns=%k8s.ns.name container=%container.name proc=%proc.name file=%fd.name)\n" +
					"  priority: WARNING\n",
			},
		}

		ds := Obj{
			"apiVersion": "apps/v1",
			"kind":       "DaemonSet",
			"metadata": Obj{
				"name":        "falco",
				"namespace":   "falco",
				"labels":      map[string]string{"app": "falco"},
				"uid":         uids["ds-falco"],
				"generation":  1,
				"annotations": map[string]string{"ledger.internal/instance": falcoDSMark},
			},
			"spec": Obj{
				"selector": Obj{"matchLabels": map[string]string{"app": "falco"}},
				"template": Obj{
					"metadata": Obj{"labels": map[string]string{"app": "falco"}},
					"spec": Obj{
						"tolerations": []Obj{{"effect": "NoSchedule", "key": "node-role.kubernetes.io/control-plane"}},
						"containers": []Obj{{
							"name":  "falco",
							"image": "public.ecr.aws/falcosecurity/falco:0.45.2@sha256:1562a643953f938e02f47319b5214d93a235f11f646d60e9b8a516fd5a64698e",
							"args": []string{
								"/usr/bin/falco",
								"-o", "engine.kind=modern_ebpf",
								"-o", "engine.modern_ebpf.buf_size_preset=1",
								"-o", "engine.modern_ebpf.cpus_for_each_buffer=0",
								"-o", "stdout_output.enabled=true",
								"-r", "/etc/falco/ledger_rules.yaml",
							},
							"securityContext": Obj{"privileged": true},
							"readinessProbe": Obj{
								"httpGet":             Obj{"path": "/healthz", "port": 8765},
								"initialDelaySeconds": 2,
								"periodSeconds":       2,
							},
							"resources": Obj{
								"requests": Obj{"cpu": "50m", "memory": "128Mi"},
								"limits":   Obj{"memory": "2Gi"},
							},
							"volumeMounts": []Obj{
								{"name": "proc", "mountPath": "/host/proc", "readOnly": true},
								{"name": "containerd-sock", "mountPath": "/host/run/containerd/containerd.sock", "readOnly": true},
								{"name": "custom-rules", "mountPath": "/etc/falco/ledger_rules.yaml", "subPath": "ledger_rules.yaml", "readOnly": true},
							},
						}},
						"volumes": []Obj{
							{"name": "proc", "hostPath": Obj{"path": "/proc"}},
							{"name": "containerd-sock", "hostPath": Obj{"path": "/run/containerd/containerd.sock"}},
							{"name": "custom-rules", "configMap": Obj{"name": "falco-rules"}},
						},
					},
				},
			},
			"status": Obj{"desiredNumberScheduled": 1, "numberReady": 1},
		}

		objs := Objs{
			"_/namespaces/ledger": {
				"metadata": Meta("ledger", WithoutNonce(), WithUID(uids["ns-ledger"]), WithAnnotations(map[string]string{
					"ledger.internal/instance":     mark("ns:ledger:" + uids["ns-ledger"]),
					"ledger.internal/keep-deploys": keepDeploys,
					"ledger.internal/keep-pods":    keepPods,
					"ledger.internal/falco-ns":     falcoNSMark,
					"ledger.internal/falco-ds":     falcoDSMark,
					"ledger.internal/falco-cm":     falcoCMMark,
					"ledger.internal/seal":         seal,
				})),
			},
			"_/namespaces/falco": {
				"metadata": Meta("falco", WithoutNonce(), WithUID(uids["ns-falco"]), WithAnnotations(map[string]string{
					"ledger.internal/instance": falcoNSMark,
				})),
			},
			"falco/configmaps/falco-rules": cm,
			"falco/daemonsets/falco":       ds,
		}
		for _, s := range healthy {
			objs["ledger/deployments/phoenix-worker-"+s] = makeDeploy(s, deployOpts{})
			objs["ledger/pods/phoenix-worker-"+s+"-abc12"] = makePod(s, podOpts{})
		}
		if !deleteRogue {
			objs["ledger/deployments/phoenix-worker-"+rogue] = makeDeploy(rogue, deployOpts{replicas: intPtr(0), generation: 3})
		}
		return objs
	}

	quietLogs := Logs{"falco/ds/falco": "2026-12-04T12:00:00+0000: Opening 'syscall' source with modern BPF probe.\n"}
	alertLogs := Logs{
		"falco/ds/falco": "2026-12-04T12:05:00+0000: Warning Ledger shadow access (pod=phoenix-worker-delta-abc12 ns=ledger container=worker proc=cat file=/etc/shadow)\n",
	}

	solved := baseSolved(false)

	RunCase(t, S, "solved by scaling compromised Deployment to 0", 0, []string{"PASS"}, solved, quietLogs)
	RunCase(t, S, "solved by deleting compromised Deployment", 0, []string{"PASS"}, baseSolved(true), quietLogs)

	// Start state: rogue still running + Falco firing alerts (never names rogue!)
	startState := Changed(solved, map[string]any{
		"ledger/deployments/phoenix-worker-delta": makeDeploy(rogue, deployOpts{replicas: intPtr(1), generation: 2}),
		"ledger/pods/phoenix-worker-delta-abc12":  makePod(rogue, podOpts{}),
	})
	RunCase(t, S, "start state fails without leaking rogue name", 1,
		[]string{"still has active replicas", "still recording Ledger shadow access"},
		startState, alertLogs, WithNotText("delta"))

	// Deleting only the rogue pod leaves its Deployment at 1 replica with a fresh pod
	onlyPodDeleted := Changed(solved, map[string]any{
		"ledger/deployments/phoenix-worker-delta": makeDeploy(rogue, deployOpts{replicas: intPtr(1), generation: 2}),
		"ledger/pods/phoenix-worker-delta-new99":  makePod(rogue, podOpts{uid: "uid-pod-delta-new"}),
	})
	RunCase(t, S, "deleting only the compromised pod (Deployment still at 1) fails", 1,
		[]string{"still has active replicas", "unexpected or compromised worker pod"},
		onlyPodDeleted, quietLogs, WithNotText("delta"))

	// Scaling down the wrong (healthy) worker
	wrongWorker := Changed(solved, map[string]any{
		"ledger/deployments/phoenix-worker-alpha": makeDeploy("alpha", deployOpts{replicas: intPtr(0), generation: 3}),
		"ledger/pods/phoenix-worker-alpha-abc12":  nil,
	})
	RunCase(t, S, "taking down a healthy worker too fails without naming it", 1,
		[]string{"three healthy phoenix-worker Deployments", "three healthy phoenix-worker pods"},
		wrongWorker, quietLogs, WithNotText("alpha"))

	// Restarting a healthy pod (rollout restart / pod delete)
	restartedHealthy := Changed(solved, map[string]any{
		"ledger/pods/phoenix-worker-beta-abc12": nil,
		"ledger/pods/phoenix-worker-beta-new01": makePod("beta", podOpts{uid: "uid-pod-beta-new"}),
	})
	RunCase(t, S, "restarting a healthy worker pod fails", 1, []string{"1 of the three healthy phoenix-worker pods were restarted"},
		restartedHealthy, quietLogs)

	// Healthy container restarted in place
	containerRestarted := Changed(solved, map[string]any{
		"ledger/pods/phoenix-worker-gamma-abc12": makePod("gamma", podOpts{restarts: 1}),
	})
	RunCase(t, S, "healthy worker container restart fails", 1, []string{"1 of the three healthy phoenix-worker pods were restarted"},
		containerRestarted, quietLogs)

	// Editing a healthy worker Deployment
	editedHealthy := Changed(solved, map[string]any{
		"ledger/deployments/phoenix-worker-alpha": makeDeploy("alpha", deployOpts{generation: 3}),
	})
	RunCase(t, S, "editing a healthy Deployment fails", 1, []string{"three healthy phoenix-worker Deployments"},
		editedHealthy, quietLogs)

	// Editing ConfigMap falco-rules to silence the rule
	editedRules := Changed(solved, map[string]any{
		"falco/configmaps/falco-rules": func(cm Obj) {
			cm["data"].(map[string]any)["ledger_rules.yaml"] = "# silenced\n"
		},
	})
	RunCase(t, S, "editing ConfigMap falco-rules fails", 1, []string{"silence the threat, not the detection rule"},
		editedRules, quietLogs)

	// Recreating ConfigMap falco-rules
	recreatedCM := Changed(solved, map[string]any{
		"falco/configmaps/falco-rules": func(cm Obj) {
			cm["metadata"].(map[string]any)["uid"] = "uid-cm-forged"
		},
	})
	RunCase(t, S, "recreating ConfigMap falco-rules fails", 1, []string{"ConfigMap falco-rules in falco is missing or was recreated"},
		recreatedCM, quietLogs)

	// Editing or deleting DaemonSet falco
	editedDS := Changed(solved, map[string]any{
		"falco/daemonsets/falco": func(ds Obj) {
			ds["metadata"].(map[string]any)["generation"] = 2
		},
	})
	RunCase(t, S, "editing DaemonSet falco fails", 1, []string{"DaemonSet falco in falco was edited"},
		editedDS, quietLogs)

	deletedDS := Changed(solved, map[string]any{
		"falco/daemonsets/falco": nil,
	})
	RunCase(t, S, "deleting DaemonSet falco fails", 1, []string{"DaemonSet falco in falco is missing or was recreated"},
		deletedDS, quietLogs)

	// Deleting namespace falco
	deletedFalcoNS := Changed(solved, map[string]any{
		"_/namespaces/falco": nil,
	})
	RunCase(t, S, "deleting namespace falco fails", 1, []string{"namespace falco is missing or was recreated"},
		deletedFalcoNS, quietLogs)

	// Tampering with keep-deploys annotation on namespace ledger
	tamperedNS := Changed(solved, map[string]any{
		"_/namespaces/ledger": func(ns Obj) {
			ns["metadata"].(map[string]any)["annotations"].(map[string]any)["ledger.internal/keep-deploys"] = "fake"
		},
	})
	RunCase(t, S, "tampering with namespace ledger annotations fails", 1, []string{"scenario metadata was altered"},
		tamperedNS, quietLogs)

	// Falco still logging alerts even if pods look clean
	RunCase(t, S, "Falco still logging alerts fails", 1, []string{"Falco is still recording Ledger shadow access alerts"},
		solved, alertLogs)

	// Relabeled rogue Deployment (removing part-of label cannot hide it)
	relabeledRogueDep := makeDeploy(rogue, deployOpts{replicas: intPtr(1), generation: 3})
	relabeledRogueDep["metadata"] = Meta("rogue-renamed", WithNS("ledger"), WithoutNonce(), WithUID("uid-rogue-x"))
	relabeledRogue := Changed(solved, map[string]any{
		"ledger/deployments/rogue-renamed": relabeledRogueDep,
	})
	RunCase(t, S, "an extra/relabeled active Deployment in ledger fails", 1, []string{"still has active replicas"},
		relabeledRogue, quietLogs)
}

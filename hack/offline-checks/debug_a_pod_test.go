package offlinechecks

import "testing"

func TestDebugAPod(t *testing.T) {
	t.Parallel()

	const (
		S         = "k8s/workloads/debug-a-pod"
		podName   = "phoenix-worker-6f9c8b7d4-abcde"
		podUID    = "11111111-2222-3333-4444-555555555555"
		wrongFlag = "sev{0000000000000000}"
	)

	flag := "sev{" + SHA256Hex(Nonce + ":" + S)[:16] + "}"
	instance := SHA256Hex(Nonce + ":instance")[:32]
	podMark := SHA256Hex(Nonce + ":pod:" + podUID)[:32]

	deploy := func(inst, mark string, gen, replicas int) Obj {
		ann := map[string]string{}
		if inst != "" {
			ann["ledger.internal/instance"] = inst
		}
		if mark != "" {
			ann["ledger.internal/pod"] = mark
		}
		return Obj{
			"metadata": Meta("phoenix-worker", WithNS("ledger"), WithoutNonce(), WithGen(gen), WithAnnotations(ann)),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"replicas": replicas, "availableReplicas": replicas},
		}
	}

	workerPod := func(name, uid, phase string, deleting, ready bool, restarts int, ephem []string) Obj {
		m := Meta(name, WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": "phoenix-worker"}), WithUID(uid))
		if deleting {
			m["deletionTimestamp"] = "2026-12-03T12:00:00Z"
		}
		spec := Obj{
			"containers": []Obj{{"name": "worker", "image": "registry.k8s.io/pause:3.10"}},
		}
		if len(ephem) > 0 {
			ecs := make([]Obj, 0, len(ephem))
			for _, n := range ephem {
				ecs = append(ecs, Obj{"name": n, "image": "quay.io/curl/curl:8.22.0", "targetContainerName": "worker"})
			}
			spec["ephemeralContainers"] = ecs
		}
		return Obj{
			"metadata": m,
			"spec":     spec,
			"status": Obj{
				"phase":             phase,
				"containerStatuses": []Obj{{"name": "worker", "ready": ready, "restartCount": restarts}},
			},
		}
	}

	solved := Objs{
		"ledger/deployments/phoenix-worker": deploy(instance, podMark, 2, 1),
		"ledger/pods/" + podName:            workerPod(podName, podUID, "Running", false, true, 0, []string{"debugger-xyz"}),
	}

	env := func(f string) map[string]string {
		return map[string]string{
			"SEV_SCENARIO_ID": S,
			"SEV_FLAG":        f,
		}
	}

	RunCase(t, S, "the reference solution", 0, []string{"PASS: startup receipt recovered"}, solved, nil, WithEnv(env(flag)))
	RunCase(t, S, "two ephemeral debug containers attached during investigation", 0, []string{"PASS"},
		Changed(solved, map[string]any{"ledger/pods/" + podName: workerPod(podName, podUID, "Running", false, true, 0, []string{"debugger-1", "debugger-2"})}),
		nil, WithEnv(env(flag)))
	RunCase(t, S, "the start state (no flag, no ephemeral container, no spoiler)", 1, []string{"no flag submitted yet"},
		Changed(solved, map[string]any{"ledger/pods/" + podName: workerPod(podName, podUID, "Running", false, true, 0, nil)}),
		nil, WithEnv(env("")), WithNotText("no ephemeral debug container"))
	RunCase(t, S, "wrong flag from another session (no spoiler)", 1, []string{"that is not the receipt written at startup"},
		Changed(solved, map[string]any{"ledger/pods/" + podName: workerPod(podName, podUID, "Running", false, true, 0, nil)}),
		nil, WithEnv(env(wrongFlag)), WithNotText("no ephemeral debug container"))
	RunCase(t, S, "right flag without attaching an ephemeral container", 1, []string{"no ephemeral debug container was attached"},
		Changed(solved, map[string]any{"ledger/pods/" + podName: workerPod(podName, podUID, "Running", false, true, 0, nil)}),
		nil, WithEnv(env(flag)))
	RunCase(t, S, "unlabelled copy pod left behind (--copy-to)", 1, []string{"extra pod(s) left in ledger (phoenix-worker-copy)"},
		Changed(solved, map[string]any{"ledger/pods/phoenix-worker-copy": Obj{"metadata": Meta("phoenix-worker-copy", WithNS("ledger"), WithoutNonce())}}),
		nil, WithEnv(env(flag)))
	RunCase(t, S, "Deployment edited (generation 3)", 1, []string{"was edited after it was deployed (generation 3)"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-worker": deploy(instance, podMark, 3, 1)}),
		nil, WithEnv(env(flag)))
	RunCase(t, S, "Deployment recreated (wrong instance mark)", 1, []string{"is not the one that was deployed"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-worker": deploy("wrong", podMark, 2, 1)}),
		nil, WithEnv(env(flag)))
	RunCase(t, S, "Deployment missing", 1, []string{"is not the one that was deployed"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-worker": nil}),
		nil, WithEnv(env(flag)))
	RunCase(t, S, "Deployment scaled to 2", 1, []string{"has 2 replicas; it was deployed with 1"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-worker": deploy(instance, podMark, 2, 2)}),
		nil, WithEnv(env(flag)))
	RunCase(t, S, "original pod deleted and replaced (different UID)", 1, []string{"is not the original phoenix-worker pod"},
		Changed(solved, map[string]any{"ledger/pods/" + podName: workerPod(podName, "99999999-9999-9999-9999-999999999999", "Running", false, true, 0, []string{"debugger-xyz"})}),
		nil, WithEnv(env(flag)))
	RunCase(t, S, "copied pod left behind (--copy-to)", 1, []string{"expected 1 phoenix-worker pod in ledger, found 2"},
		Changed(solved, map[string]any{"ledger/pods/phoenix-worker-copy": workerPod("phoenix-worker-copy", "aaaaaaaa", "Running", false, true, 0, []string{"debugger-xyz"})}),
		nil, WithEnv(env(flag)))
	RunCase(t, S, "pod deleted (0 pods)", 1, []string{"expected 1 phoenix-worker pod in ledger, found 0"},
		Changed(solved, map[string]any{"ledger/pods/" + podName: nil}),
		nil, WithEnv(env(flag)))
	RunCase(t, S, "pod is Terminating", 1, []string{"is not running intact (phase: Running, terminating)"},
		Changed(solved, map[string]any{"ledger/pods/" + podName: workerPod(podName, podUID, "Running", true, true, 0, []string{"debugger-xyz"})}),
		nil, WithEnv(env(flag)))
	RunCase(t, S, "pod is Pending", 1, []string{"is not running intact (phase: Pending)"},
		Changed(solved, map[string]any{"ledger/pods/" + podName: workerPod(podName, podUID, "Pending", false, true, 0, []string{"debugger-xyz"})}),
		nil, WithEnv(env(flag)))
	RunCase(t, S, "worker container restarted", 1, []string{"restarted (1 times); it must stay at 0 restarts"},
		Changed(solved, map[string]any{"ledger/pods/" + podName: workerPod(podName, podUID, "Running", false, true, 1, []string{"debugger-xyz"})}),
		nil, WithEnv(env(flag)))
	RunCase(t, S, "worker container not ready", 1, []string{"container worker in pod " + podName + " is not ready"},
		Changed(solved, map[string]any{"ledger/pods/" + podName: workerPod(podName, podUID, "Running", false, false, 0, []string{"debugger-xyz"})}),
		nil, WithEnv(env(flag)))
	RunCase(t, S, "bootstrap Secret recreated", 1, []string{"Secret ledger-bootstrap exists in ledger"},
		Changed(solved, map[string]any{"ledger/secrets/ledger-bootstrap": Obj{"metadata": Meta("ledger-bootstrap", WithNS("ledger"), WithoutNonce())}}),
		nil, WithEnv(env(flag)))
}

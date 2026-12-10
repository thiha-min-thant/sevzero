package offlinechecks

import (
	"fmt"
	"testing"
)

func TestProfileOnTheNode(t *testing.T) {
	t.Parallel()

	const (
		S       = "k8s/security/profile-on-the-node"
		rollout = "rollout status*\t\n"
	)

	localProfile := Obj{"type": "Localhost", "localhostProfile": "ledger/no-chmod.json"}

	type deployOpts struct {
		podProfile       Obj
		removePodProfile bool
		containerProfile Obj
		edit             func(spec Obj)
		noNonce          bool
		replicas         int
	}

	deploy := func(o deployOpts) Obj {
		replicas := o.replicas
		if replicas == 0 {
			replicas = 1
		}
		podSC := Obj{
			"runAsNonRoot":   true,
			"runAsUser":      1000,
			"runAsGroup":     1000,
			"seccompProfile": Obj{"type": "Unconfined"},
		}
		if o.removePodProfile {
			delete(podSC, "seccompProfile")
		} else if o.podProfile != nil {
			podSC["seccompProfile"] = o.podProfile
		}

		cSC := Obj{
			"allowPrivilegeEscalation": false,
			"readOnlyRootFilesystem":   true,
			"capabilities":             Obj{"drop": []string{"ALL"}},
		}
		if o.containerProfile != nil {
			cSC["seccompProfile"] = o.containerProfile
		}

		metaObj := Obj{
			"name":       "phoenix-importer",
			"namespace":  "ledger",
			"labels":     map[string]string{"app": "phoenix-importer"},
			"generation": 3,
		}
		if !o.noNonce {
			metaObj["annotations"] = map[string]string{"ledger.internal/instance": Nonce}
		}

		spec := Obj{
			"securityContext": podSC,
			"containers": []Obj{{
				"name":  "importer",
				"image": "quay.io/curl/curl:8.22.0",
				"command": []string{
					"/bin/sh",
					"-c",
					"trap 'exit 0' TERM\n" +
						": > /var/lib/phoenix/scratch/probe\n" +
						"while true; do\n" +
						"  if chmod 640 /var/lib/phoenix/scratch/probe 2>/dev/null; then\n" +
						"    echo \"$(date -u +%FT%TZ) phoenix-importer: chmod allowed\"\n" +
						"  else\n" +
						"    echo \"$(date -u +%FT%TZ) phoenix-importer: chmod refused\"\n" +
						"  fi\n" +
						"  sleep 5\n" +
						"done\n",
				},
				"resources": Obj{
					"requests": Obj{"cpu": "10m", "memory": "16Mi"},
					"limits":   Obj{"cpu": "100m", "memory": "64Mi"},
				},
				"securityContext": cSC,
				"volumeMounts":    []Obj{{"name": "scratch", "mountPath": "/var/lib/phoenix/scratch"}},
			}},
			"volumes": []Obj{{"name": "scratch", "emptyDir": Obj{}}},
		}
		if o.edit != nil {
			o.edit(spec)
		}

		return Obj{
			"apiVersion": "apps/v1",
			"kind":       "Deployment",
			"metadata":   metaObj,
			"spec": Obj{
				"replicas": replicas,
				"selector": Obj{"matchLabels": map[string]string{"app": "phoenix-importer"}},
				"template": Obj{
					"metadata": Obj{"labels": map[string]string{"app": "phoenix-importer"}},
					"spec":     spec,
				},
			},
			"status": Obj{
				"replicas":          replicas,
				"updatedReplicas":   replicas,
				"availableReplicas": replicas,
			},
		}
	}

	state := func(dep Obj, pods, terminating []string) Objs {
		if pods == nil {
			pods = []string{"phoenix-importer-new"}
		}
		s := Objs{"ledger/deployments/phoenix-importer": dep}
		for _, name := range pods {
			s["ledger/pods/"+name] = Obj{
				"metadata": Meta(name, WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": "phoenix-importer"})),
			}
		}
		for _, name := range terminating {
			m := Meta(name, WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": "phoenix-importer"}))
			m["deletionTimestamp"] = "2026-11-30T12:00:00Z"
			s["ledger/pods/"+name] = Obj{"metadata": m}
		}
		return s
	}

	makeLog := func(line string) Logs {
		return Logs{
			"ledger/phoenix-importer-new": fmt.Sprintf(
				"2026-11-30T12:00:00Z phoenix-importer: chmod allowed\n2026-11-30T12:00:05Z phoenix-importer: %s\n",
				line,
			),
		}
	}

	refused := makeLog("chmod refused")
	allowed := makeLog("chmod allowed")

	RunCase(t, S, "the reference solution: the pod's profile", 0, []string{"PASS"},
		state(deploy(deployOpts{podProfile: localProfile}), nil, nil), refused, WithTable(rollout))
	RunCase(t, S, "the profile on the container instead", 0, []string{"PASS"},
		state(deploy(deployOpts{removePodProfile: true, containerProfile: localProfile}), nil, nil), refused, WithTable(rollout))
	RunCase(t, S, "the container's profile wins over the pod's", 0, []string{"PASS"},
		state(deploy(deployOpts{podProfile: Obj{"type": "RuntimeDefault"}, containerProfile: localProfile}), nil, nil), refused, WithTable(rollout))
	RunCase(t, S, "the start state", 1, []string{"still runs with seccomp switched off (Unconfined)"},
		state(deploy(deployOpts{}), nil, nil), allowed, WithTable(rollout))
	RunCase(t, S, "RuntimeDefault", 1, []string{"runs under the runtime's default profile"},
		state(deploy(deployOpts{podProfile: Obj{"type": "RuntimeDefault"}}), nil, nil), allowed, WithTable(rollout))
	RunCase(t, S, "the absolute path", 1, []string{"names the profile '/var/lib/kubelet/seccomp/ledger/no-chmod.json'"},
		state(deploy(deployOpts{podProfile: Obj{"type": "Localhost", "localhostProfile": "/var/lib/kubelet/seccomp/ledger/no-chmod.json"}}), nil, nil),
		allowed, WithTable(rollout))
	RunCase(t, S, "the file name without its directory", 1, []string{"names the profile 'no-chmod.json'"},
		state(deploy(deployOpts{podProfile: Obj{"type": "Localhost", "localhostProfile": "no-chmod.json"}}), nil, nil),
		allowed, WithTable(rollout))
	RunCase(t, S, "no profile anywhere", 1, []string{"has no seccomp profile set"},
		state(deploy(deployOpts{removePodProfile: true}), nil, nil), allowed, WithTable(rollout))
	RunCase(t, S, "a container profile that switches it off again", 1, []string{"still runs with seccomp switched off"},
		state(deploy(deployOpts{podProfile: localProfile, containerProfile: Obj{"type": "Unconfined"}}), nil, nil), allowed, WithTable(rollout))
	RunCase(t, S, "the chmod taken out of the command", 1, []string{"image, command or another security setting was changed"},
		state(deploy(deployOpts{
			podProfile: localProfile,
			edit: func(spec Obj) {
				spec["containers"].([]Obj)[0]["command"] = []string{"/bin/sh", "-c", "sleep 3600"}
			},
		}), nil, nil), refused, WithTable(rollout))
	RunCase(t, S, "another image", 1, []string{"image, command or another security setting was changed"},
		state(deploy(deployOpts{
			podProfile: localProfile,
			edit: func(spec Obj) {
				spec["containers"].([]Obj)[0]["image"] = "busybox:1.36"
			},
		}), nil, nil), refused, WithTable(rollout))
	RunCase(t, S, "running as root on the way", 1, []string{"image, command or another security setting was changed"},
		state(deploy(deployOpts{
			podProfile: localProfile,
			edit: func(spec Obj) {
				spec["securityContext"].(Obj)["runAsUser"] = 0
			},
		}), nil, nil), refused, WithTable(rollout))
	RunCase(t, S, "capabilities back", 1, []string{"image, command or another security setting was changed"},
		state(deploy(deployOpts{
			podProfile: localProfile,
			edit: func(spec Obj) {
				delete(spec["containers"].([]Obj)[0]["securityContext"].(Obj), "capabilities")
			},
		}), nil, nil), refused, WithTable(rollout))
	RunCase(t, S, "a sidecar added", 1, []string{"image, command or another security setting was changed"},
		state(deploy(deployOpts{
			podProfile: localProfile,
			edit: func(spec Obj) {
				spec["containers"] = append(spec["containers"].([]Obj), Obj{"name": "x", "image": "busybox:1.36"})
			},
		}), nil, nil), refused, WithTable(rollout))
	RunCase(t, S, "the Deployment recreated", 1, []string{"is not the one that was deployed"},
		state(deploy(deployOpts{podProfile: localProfile, noNonce: true}), nil, nil), refused, WithTable(rollout))
	RunCase(t, S, "scaled to two", 1, []string{"was scaled to 2 replicas"},
		state(deploy(deployOpts{podProfile: localProfile, replicas: 2}), []string{"a", "b"}, nil), refused, WithTable(rollout))
	RunCase(t, S, "the container is never created", 1, []string{"phoenix-importer is not running"},
		state(deploy(deployOpts{podProfile: localProfile}), nil, nil), refused, WithTable("rollout status*\t!1\n"))
	RunCase(t, S, "the profile is named and the call still goes through", 1,
		[]string{"is not refused the chmod; its latest line: phoenix-importer: chmod allowed"},
		state(deploy(deployOpts{podProfile: localProfile}), nil, nil), allowed, WithTable(rollout))
	RunCase(t, S, "the old pod is still terminating beside the new one", 0, []string{"PASS"},
		state(deploy(deployOpts{podProfile: localProfile}), nil, []string{"phoenix-importer-old"}), refused, WithTable(rollout))
}

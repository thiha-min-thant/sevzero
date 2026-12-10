package offlinechecks

import (
	"fmt"
	"strings"
	"testing"
)

func TestReduceHostFootprint(t *testing.T) {
	t.Parallel()

	const (
		S       = "k8s/security/reduce-host-footprint"
		nodeNet = "net:[4026531992]"
		nodePID = "pid:[4026531836]"
		nodeIPC = "ipc:[4026531839]"
		podNet  = "net:[4026533101]"
		podPID  = "pid:[4026533102]"
		podIPC  = "ipc:[4026533103]"

		uidNS    = "uid-ns-ledger"
		uidAgent = "uid-deploy-agent"
		uidSvc   = "uid-svc-agent"
		uidWeb   = "uid-deploy-web"
	)

	mark := func(val string) string {
		return SHA256Hex(Nonce + ":" + val)[:16]
	}

	type execOpts struct {
		uid          string
		gid          string
		net          string
		pid          string
		ipc          string
		token        string
		started      string
		capEff       string
		capBnd       string
		nnp          string
		seccomp      string
		mountRoot    string
		mountPhoenix string
		noPhoenix    bool
		mountHostEtc string
	}
	execOutput := func(o execOpts) string {
		if o.uid == "" {
			o.uid = "10001"
		}
		if o.gid == "" {
			o.gid = "10001"
		}
		if o.net == "" {
			o.net = podNet
		}
		if o.pid == "" {
			o.pid = podPID
		}
		if o.ipc == "" {
			o.ipc = podIPC
		}
		if o.token == "" {
			o.token = "no"
		}
		if o.started == "" {
			o.started = "yes"
		}
		if o.capEff == "" {
			o.capEff = "0000000000000000"
		}
		if o.capBnd == "" {
			o.capBnd = "0000000000000000"
		}
		if o.nnp == "" {
			o.nnp = "1"
		}
		if o.seccomp == "" {
			o.seccomp = "2"
		}
		if o.mountRoot == "" {
			o.mountRoot = "ro,relatime"
		}
		if !o.noPhoenix && o.mountPhoenix == "" {
			o.mountPhoenix = "rw,relatime"
		}
		lines := []string{
			o.uid,
			o.gid,
			o.net,
			o.pid,
			o.ipc,
			"token=" + o.token,
			"started=" + o.started,
			"CapEff:\t" + o.capEff,
			"CapBnd:\t" + o.capBnd,
			"NoNewPrivs:\t" + o.nnp,
			"Seccomp:\t" + o.seccomp,
			"overlay / overlay " + o.mountRoot + " 0 0",
		}
		if o.mountPhoenix != "" {
			lines = append(lines, "/dev/vda1 /run/phoenix ext4 "+o.mountPhoenix+" 0 0")
		}
		if o.mountHostEtc != "" {
			lines = append(lines, "/dev/vda1 /host/etc ext4 "+o.mountHostEtc+" 0 0")
		}
		return strings.Join(lines, `\n`) + `\n`
	}

	makeTable := func(probeOut string, rolloutOK bool) string {
		var lines []string
		if !rolloutOK {
			lines = append(lines, "rollout status*\t!1")
		}
		if probeOut != "" {
			lines = append(lines, "*exec phoenix-agent-new*\t"+probeOut)
		}
		return strings.Join(lines, "\n") + "\n"
	}

	agentBase := func() Obj {
		return Obj{
			"apiVersion": "apps/v1",
			"kind":       "Deployment",
			"metadata": Obj{
				"name":      "phoenix-agent",
				"namespace": "ledger",
				"labels":    map[string]string{"app": "phoenix-agent"},
			},
			"spec": Obj{
				"replicas": 1,
				"selector": Obj{"matchLabels": map[string]string{"app": "phoenix-agent"}},
				"template": Obj{
					"metadata": Obj{"labels": map[string]string{"app": "phoenix-agent"}},
					"spec": Obj{
						"hostNetwork":                  true,
						"hostPID":                      true,
						"hostIPC":                      true,
						"dnsPolicy":                    "ClusterFirstWithHostNet",
						"automountServiceAccountToken": true,
						"containers": []Obj{{
							"name":  "agent",
							"image": "registry.k8s.io/e2e-test-images/agnhost:2.57",
							"command": []string{
								"/bin/sh",
								"-c",
								"mkdir -p /var/run/phoenix && date -u +%FT%TZ > /var/run/phoenix/started && exec /agnhost netexec --http-port=8080\n",
							},
							"ports": []Obj{{"name": "http", "containerPort": 8080}},
							"readinessProbe": Obj{
								"httpGet":             Obj{"path": "/hostname", "port": 8080},
								"initialDelaySeconds": 1,
								"periodSeconds":       2,
							},
							"resources": Obj{
								"requests": Obj{"cpu": "10m", "memory": "32Mi"},
								"limits":   Obj{"cpu": "150m", "memory": "128Mi"},
							},
							"securityContext": Obj{
								"privileged": true,
								"runAsUser":  0,
							},
							"volumeMounts": []Obj{{"name": "host-etc", "mountPath": "/host/etc"}},
						}},
						"volumes": []Obj{{
							"name":     "host-etc",
							"hostPath": Obj{"path": "/etc", "type": "Directory"},
						}},
					},
				},
			},
		}
	}

	solvedAgent := func() Obj {
		d := agentBase()
		m := d["metadata"].(Obj)
		m["uid"] = uidAgent
		m["generation"] = 3
		m["annotations"] = map[string]string{"ledger.internal/instance": mark("deploy:phoenix-agent:" + uidAgent)}
		d["status"] = Obj{"replicas": 1, "updatedReplicas": 1, "availableReplicas": 1}
		spec := d["spec"].(Obj)["template"].(Obj)["spec"].(Obj)
		spec["hostNetwork"] = false
		spec["hostPID"] = false
		spec["hostIPC"] = false
		spec["dnsPolicy"] = "ClusterFirst"
		spec["automountServiceAccountToken"] = false
		spec["securityContext"] = Obj{
			"runAsNonRoot":   true,
			"runAsUser":      10001,
			"runAsGroup":     10001,
			"seccompProfile": Obj{"type": "RuntimeDefault"},
		}
		spec["volumes"] = []Obj{{"name": "scratch", "emptyDir": Obj{}}}
		c := spec["containers"].([]Obj)[0]
		c["securityContext"] = Obj{
			"privileged":               false,
			"runAsNonRoot":             true,
			"runAsUser":                10001,
			"runAsGroup":               10001,
			"allowPrivilegeEscalation": false,
			"readOnlyRootFilesystem":   true,
			"capabilities":             Obj{"drop": []string{"ALL"}},
		}
		c["volumeMounts"] = []Obj{{"name": "scratch", "mountPath": "/var/run/phoenix"}}
		return d
	}

	agentMark := mark("deploy:phoenix-agent:" + uidAgent)
	svcMark := mark("svc:phoenix-agent:" + uidSvc)
	webMark := mark("deploy:phoenix-web:" + uidWeb)
	nnMark := mark("net:" + nodeNet)
	npMark := mark("pid:" + nodePID)
	niMark := mark("ipc:" + nodeIPC)
	seal := mark(fmt.Sprintf("seal:%s|%s|%s|%s|%s|%s", agentMark, svcMark, webMark, nnMark, npMark, niMark))

	svcObj := Obj{
		"apiVersion": "v1",
		"kind":       "Service",
		"metadata": Obj{
			"name":        "phoenix-agent",
			"namespace":   "ledger",
			"labels":      map[string]string{"app": "phoenix-agent"},
			"uid":         uidSvc,
			"annotations": map[string]string{"ledger.internal/instance": svcMark},
		},
		"spec": Obj{
			"selector": map[string]string{"app": "phoenix-agent"},
			"ports":    []Obj{{"name": "http", "port": 8080, "targetPort": 8080}},
		},
	}

	webObj := Obj{
		"apiVersion": "apps/v1",
		"kind":       "Deployment",
		"metadata": Obj{
			"name":        "phoenix-web",
			"namespace":   "ledger",
			"labels":      map[string]string{"app": "phoenix-web"},
			"uid":         uidWeb,
			"generation":  2,
			"annotations": map[string]string{"ledger.internal/instance": webMark},
		},
		"spec": Obj{
			"replicas": 1,
			"selector": Obj{"matchLabels": map[string]string{"app": "phoenix-web"}},
			"template": Obj{
				"metadata": Obj{"labels": map[string]string{"app": "phoenix-web"}},
				"spec": Obj{
					"automountServiceAccountToken": false,
					"securityContext": Obj{
						"runAsNonRoot":   true,
						"runAsUser":      10001,
						"runAsGroup":     10001,
						"seccompProfile": Obj{"type": "RuntimeDefault"},
					},
					"containers": []Obj{{
						"name":  "web",
						"image": "quay.io/curl/curl:8.22.0",
						"command": []string{
							"/bin/sh",
							"-c",
							"trap 'exit 0' TERM\n" +
								"while true; do\n" +
								"  body=$(curl -fsS --max-time 2 http://phoenix-agent.ledger.svc.cluster.local:8080/hostname 2>/dev/null)\n" +
								"  if [ -n \"$body\" ]; then\n" +
								"    echo \"$(date -u +%FT%TZ) ok $body\"\n" +
								"  else\n" +
								"    echo \"$(date -u +%FT%TZ) unreachable\"\n" +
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
					}},
				},
			},
		},
		"status": Obj{"replicas": 1, "updatedReplicas": 1, "availableReplicas": 1},
	}

	solved := Objs{
		"_/namespaces/ledger": {
			"metadata": Meta("ledger", WithoutNonce(), WithUID(uidNS), WithAnnotations(map[string]string{
				"ledger.internal/instance":     mark("ns:ledger:" + uidNS),
				"ledger.internal/agent-deploy": agentMark,
				"ledger.internal/agent-svc":    svcMark,
				"ledger.internal/web-deploy":   webMark,
				"ledger.internal/node-net":     nnMark,
				"ledger.internal/node-pid":     npMark,
				"ledger.internal/node-ipc":     niMark,
				"ledger.internal/seal":         seal,
			})),
		},
		"ledger/deployments/phoenix-agent": solvedAgent(),
		"ledger/services/phoenix-agent":    svcObj,
		"ledger/deployments/phoenix-web":   webObj,
		"ledger/pods/phoenix-agent-new": {
			"metadata": Meta("phoenix-agent-new", WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": "phoenix-agent"})),
			"status":   Obj{"podIP": "10.244.0.15", "hostIP": "172.18.0.2"},
		},
		"ledger/pods/phoenix-web-1": {
			"metadata": Meta("phoenix-web-1", WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": "phoenix-web"})),
		},
	}

	okLogs := Logs{"ledger/phoenix-web-1": "2026-12-04T12:00:00Z ok phoenix-agent-new\n"}
	failLogs := Logs{"ledger/phoenix-web-1": "2026-12-04T12:00:00Z unreachable\n"}
	okTbl := makeTable(execOutput(execOpts{}), true)

	RunCase(t, S, "reference solution passes", 0, []string{"PASS"}, solved, okLogs, WithTable(okTbl))

	// Start state: all host flags + privileged + root + hostPath + token + no seccomp
	startAgent := agentBase()
	startMeta := startAgent["metadata"].(Obj)
	startMeta["uid"] = uidAgent
	startMeta["generation"] = 2
	startMeta["annotations"] = map[string]string{"ledger.internal/instance": mark("deploy:phoenix-agent:" + uidAgent)}
	startAgent["status"] = Obj{"replicas": 1, "updatedReplicas": 1, "availableReplicas": 1}

	startObjs := Changed(solved, map[string]any{
		"ledger/deployments/phoenix-agent": startAgent,
		"ledger/pods/phoenix-agent-new": Obj{
			"metadata": Meta("phoenix-agent-new", WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": "phoenix-agent"})),
			"status":   Obj{"podIP": "172.18.0.2", "hostIP": "172.18.0.2"},
		},
	})
	startTbl := makeTable(execOutput(execOpts{
		uid: "0", gid: "0", net: nodeNet, pid: nodePID, ipc: nodeIPC,
		token: "yes", capEff: "000001ffffffffff", capBnd: "000001ffffffffff",
		nnp: "0", seccomp: "0", mountRoot: "rw,relatime", noPhoenix: true, mountHostEtc: "rw,relatime",
	}), true)
	RunCase(t, S, "start state fails on host namespaces, privileged, hostPath, capabilities, token and rootfs", 1, []string{
		"hostNetwork: true", "hostPID: true", "hostIPC: true", "privileged: true",
		"hostPath volume(s)", "shares the host node's network namespace",
		"shares the host node's PID namespace", "shares the host node's IPC namespace",
		"ServiceAccount token is still mounted", "root filesystem is writable",
	}, startObjs, Logs{"ledger/phoenix-web-1": "2026-12-04T12:00:00Z ok sev-control-plane\n"}, WithTable(startTbl))

	// Leaving hostNetwork enabled
	RunCase(t, S, "hostNetwork left true fails", 1, []string{"hostNetwork: true", "shares the host node's network namespace"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-agent": func(d Obj) {
				d["spec"].(map[string]any)["template"].(map[string]any)["spec"].(map[string]any)["hostNetwork"] = true
			},
		}), okLogs, WithTable(makeTable(execOutput(execOpts{net: nodeNet}), true)))

	// Leaving hostPID enabled
	RunCase(t, S, "hostPID left true fails", 1, []string{"hostPID: true", "shares the host node's PID namespace"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-agent": func(d Obj) {
				d["spec"].(map[string]any)["template"].(map[string]any)["spec"].(map[string]any)["hostPID"] = true
			},
		}), okLogs, WithTable(makeTable(execOutput(execOpts{pid: nodePID}), true)))

	// Leaving hostIPC enabled
	RunCase(t, S, "hostIPC left true fails", 1, []string{"hostIPC: true", "shares the host node's IPC namespace"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-agent": func(d Obj) {
				d["spec"].(map[string]any)["template"].(map[string]any)["spec"].(map[string]any)["hostIPC"] = true
			},
		}), okLogs, WithTable(makeTable(execOutput(execOpts{ipc: nodeIPC}), true)))

	// Leaving hostPath instead of emptyDir
	RunCase(t, S, "using hostPath for /var/run/phoenix fails", 1, []string{"hostPath volume(s)", "is not an emptyDir volume"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-agent": func(d Obj) {
				d["spec"].(map[string]any)["template"].(map[string]any)["spec"].(map[string]any)["volumes"] = []Obj{
					{"name": "scratch", "hostPath": Obj{"path": "/tmp/phoenix"}},
				}
			},
		}), okLogs, WithTable(okTbl))

	// Leaving ServiceAccount token mounted
	RunCase(t, S, "leaving ServiceAccount token mounted fails", 1, []string{"ServiceAccount token is still mounted"},
		solved, okLogs, WithTable(makeTable(execOutput(execOpts{token: "yes"}), true)))

	// Capabilities not dropped
	RunCase(t, S, "capabilities not dropped fails", 1, []string{"bounding set"},
		solved, okLogs, WithTable(makeTable(execOutput(execOpts{capBnd: "00000000a80425fb"}), true)))

	// allowPrivilegeEscalation not false
	RunCase(t, S, "NoNewPrivs 0 fails", 1, []string{"allowPrivilegeEscalation: false"},
		solved, okLogs, WithTable(makeTable(execOutput(execOpts{nnp: "0"}), true)))

	// seccomp Unconfined
	RunCase(t, S, "seccomp Unconfined fails", 1, []string{"seccompProfile type is 'Unconfined'", "without an active seccomp filter"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-agent": func(d Obj) {
				d["spec"].(map[string]any)["template"].(map[string]any)["spec"].(map[string]any)["securityContext"].(map[string]any)["seccompProfile"] = Obj{"type": "Unconfined"}
			},
		}), okLogs, WithTable(makeTable(execOutput(execOpts{seccomp: "0"}), true)))

	// Writable root filesystem
	RunCase(t, S, "writable root filesystem fails", 1, []string{"root filesystem is writable"},
		solved, okLogs, WithTable(makeTable(execOutput(execOpts{mountRoot: "rw,relatime"}), true)))

	// Wrong UID/GID
	RunCase(t, S, "running as uid 0 fails", 1, []string{"runs as uid 0 gid 0, not 10001:10001"},
		solved, okLogs, WithTable(makeTable(execOutput(execOpts{uid: "0", gid: "0"}), true)))

	// Recreating Deployment phoenix-agent
	RunCase(t, S, "recreating Deployment phoenix-agent fails", 1, []string{"is not the one that was deployed"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-agent": func(d Obj) {
				d["metadata"].(map[string]any)["uid"] = "uid-forged"
			},
		}), okLogs, WithTable(okTbl))

	// Changing command of phoenix-agent
	RunCase(t, S, "changing command of phoenix-agent fails", 1, []string{"command was changed"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-agent": func(d Obj) {
				c := d["spec"].(map[string]any)["template"].(map[string]any)["spec"].(map[string]any)["containers"].([]any)[0].(map[string]any)
				c["command"] = []string{"/agnhost", "netexec", "--http-port=8080"}
			},
		}), okLogs, WithTable(okTbl))

	// Editing collateral phoenix-web
	RunCase(t, S, "editing phoenix-web fails", 1, []string{"Deployment phoenix-web was edited"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-web": func(d Obj) {
				d["metadata"].(map[string]any)["generation"] = 3
			},
		}), okLogs, WithTable(okTbl))

	// Editing collateral Service phoenix-agent
	RunCase(t, S, "editing Service phoenix-agent fails", 1, []string{"Service phoenix-agent was modified"},
		Changed(solved, map[string]any{
			"ledger/services/phoenix-agent": func(s Obj) {
				s["spec"].(map[string]any)["ports"].([]any)[0].(map[string]any)["port"] = 8081
			},
		}), okLogs, WithTable(okTbl))

	// phoenix-web not receiving responses from live pod
	RunCase(t, S, "phoenix-web unreachable fails", 1, []string{"not getting 200 responses from the live phoenix-agent pod"},
		solved, failLogs, WithTable(okTbl))

	// Rollout failed (e.g. CrashLoopBackOff from missing emptyDir)
	RunCase(t, S, "rollout failed fails", 1, []string{"phoenix-agent has not finished rolling out"},
		solved, okLogs, WithTable(makeTable("", false)))
}

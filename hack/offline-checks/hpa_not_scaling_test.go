package offlinechecks

import "testing"

func TestHPANotScaling(t *testing.T) {
	t.Parallel()

	const S = "k8s/resources/hpa-not-scaling"

	makeAPIPod := func(name, cpuReq, phase string, ready bool, ownerKind string, deleting bool) Obj {
		m := Meta(name, WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": "phoenix-api"}))
		if ownerKind != "" {
			m["ownerReferences"] = []Obj{{"controller": true, "kind": ownerKind, "name": "phoenix-api-rs"}}
		}
		if deleting {
			m["deletionTimestamp"] = "2026-12-04T12:00:00Z"
		}
		reqs := Obj{"memory": "16Mi"}
		if cpuReq != "" {
			reqs["cpu"] = cpuReq
		}
		return Obj{
			"metadata": m,
			"spec":     Obj{"containers": []Obj{{"name": "api", "resources": Obj{"requests": reqs, "limits": Obj{"memory": "64Mi"}}}}},
			"status": Obj{
				"phase":             phase,
				"containerStatuses": []Obj{{"name": "api", "ready": ready, "restartCount": 0}},
			},
		}
	}

	apiCmd := []string{
		"/bin/sh",
		"-c",
		`trap 'kill "${srv:-}" 2>/dev/null || true; exit 0' TERM
nc -lk -p 8080 -e /bin/sh -c '
  IFS= read -r req || true
  cr=$(printf "\r")
  while IFS= read -r hdr; do
    [ -z "${hdr%"$cr"}" ] && break
  done
  case "$req" in
    GET\ /work*)
      awk "BEGIN { getline t < \"/proc/uptime\"; split(t, a); s=a[1]; x=0; do { for (i=0; i<4000; i++) x += sqrt(i); close(\"/proc/uptime\"); getline t < \"/proc/uptime\"; split(t, a) } while (a[1]-s < 0.04) }"
      ;;
  esac
  printf "HTTP/1.1 200 OK\r\nContent-Length: 3\r\nConnection: close\r\n\r\nok\n"
' &
srv=$!
wait "$srv"
`,
	}

	wrenCmd := []string{
		"/bin/sh",
		"-c",
		"trap 'exit 0' TERM\nwhile true; do\n  curl -fsS --max-time 2 http://phoenix-api:8080/work >/dev/null 2>&1 || true\n  usleep 420000\ndone\n",
	}

	solved := Objs{
		"kube-system/deployments/metrics-server": {
			"metadata": Meta("metrics-server", WithNS("kube-system"), WithoutNonce(), WithGen(2)),
			"status":   Obj{"availableReplicas": 1},
		},
		"_/apiservices/v1beta1.metrics.k8s.io": {
			"metadata": Meta("v1beta1.metrics.k8s.io", WithoutNonce()),
			"status":   Obj{"conditions": []Obj{{"type": "Available", "status": "True"}}},
		},
		"ledger/deployments/phoenix-api": {
			"apiVersion": "apps/v1",
			"kind":       "Deployment",
			"metadata":   Meta("phoenix-api", WithNS("ledger"), WithGen(3), WithLabels(map[string]string{"app": "phoenix-api"})),
			"spec": Obj{
				"replicas": 3,
				"selector": Obj{"matchLabels": map[string]string{"app": "phoenix-api"}},
				"template": Obj{
					"metadata": Obj{"labels": map[string]string{"app": "phoenix-api"}},
					"spec": Obj{
						"automountServiceAccountToken": false,
						"securityContext": Obj{
							"runAsNonRoot":   true,
							"runAsUser":      10001,
							"runAsGroup":     10001,
							"seccompProfile": Obj{"type": "RuntimeDefault"},
						},
						"containers": []Obj{{
							"name":    "api",
							"image":   "quay.io/curl/curl:8.22.0",
							"command": apiCmd,
							"ports":   []Obj{{"name": "http", "containerPort": 8080}},
							"readinessProbe": Obj{
								"httpGet":             Obj{"path": "/healthz", "port": "http"},
								"initialDelaySeconds": 1,
								"periodSeconds":       3,
							},
							"resources": Obj{
								"requests": Obj{"memory": "16Mi", "cpu": "50m"},
								"limits":   Obj{"memory": "64Mi"},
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
			"status": Obj{"replicas": 3, "readyReplicas": 3, "availableReplicas": 3, "updatedReplicas": 3},
		},
		"ledger/services/phoenix-api": {
			"apiVersion": "v1",
			"kind":       "Service",
			"metadata":   Meta("phoenix-api", WithNS("ledger"), WithLabels(map[string]string{"app": "phoenix-api"})),
			"spec": Obj{
				"type":     "ClusterIP",
				"selector": map[string]string{"app": "phoenix-api"},
				"ports":    []Obj{{"name": "http", "port": 8080, "targetPort": "http"}},
			},
		},
		"ledger/deployments/wren-load": {
			"apiVersion": "apps/v1",
			"kind":       "Deployment",
			"metadata":   Meta("wren-load", WithNS("ledger"), WithGen(2), WithLabels(map[string]string{"app": "wren-load"})),
			"spec": Obj{
				"replicas": 1,
				"selector": Obj{"matchLabels": map[string]string{"app": "wren-load"}},
				"template": Obj{
					"metadata": Obj{"labels": map[string]string{"app": "wren-load"}},
					"spec": Obj{
						"automountServiceAccountToken": false,
						"securityContext": Obj{
							"runAsNonRoot":   true,
							"runAsUser":      10001,
							"runAsGroup":     10001,
							"seccompProfile": Obj{"type": "RuntimeDefault"},
						},
						"containers": []Obj{{
							"name":    "load",
							"image":   "quay.io/curl/curl:8.22.0",
							"command": wrenCmd,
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
			"status": Obj{"replicas": 1, "availableReplicas": 1},
		},
		"ledger/horizontalpodautoscalers/phoenix-api-hpa": {
			"apiVersion": "autoscaling/v2",
			"kind":       "HorizontalPodAutoscaler",
			"metadata":   Meta("phoenix-api-hpa", WithNS("ledger"), WithLabels(map[string]string{"app": "phoenix-api"})),
			"spec": Obj{
				"scaleTargetRef": Obj{"apiVersion": "apps/v1", "kind": "Deployment", "name": "phoenix-api"},
				"minReplicas":    1,
				"maxReplicas":    4,
				"metrics": []Obj{{
					"type": "Resource",
					"resource": Obj{
						"name":   "cpu",
						"target": Obj{"type": "Utilization", "averageUtilization": 50},
					},
				}},
			},
			"status": Obj{
				"currentReplicas": 3,
				"desiredReplicas": 3,
				"conditions": []Obj{
					{"type": "AbleToScale", "status": "True", "reason": "ReadyForNewScale"},
					{"type": "ScalingActive", "status": "True", "reason": "ValidMetricFound"},
				},
				"currentMetrics": []Obj{{
					"type": "Resource",
					"resource": Obj{
						"name":    "cpu",
						"current": Obj{"averageUtilization": 140, "averageValue": "70m"},
					},
				}},
			},
		},
		"ledger/pods/phoenix-api-a": makeAPIPod("phoenix-api-a", "50m", "Running", true, "ReplicaSet", false),
		"ledger/pods/phoenix-api-b": makeAPIPod("phoenix-api-b", "50m", "Running", true, "ReplicaSet", false),
		"ledger/pods/phoenix-api-c": makeAPIPod("phoenix-api-c", "50m", "Running", true, "ReplicaSet", false),
	}

	RunCase(t, S, "solved state passes", 0, []string{"PASS"}, solved, nil)

	// Start state: missing requests.cpu, maxReplicas=1, ScalingActive=False, 1 replica
	startState := Changed(solved, map[string]any{
		"ledger/deployments/phoenix-api": func(o Obj) {
			reqs := o["spec"].(map[string]any)["template"].(map[string]any)["spec"].(map[string]any)["containers"].([]any)[0].(map[string]any)["resources"].(map[string]any)["requests"].(map[string]any)
			delete(reqs, "cpu")
			o["spec"].(map[string]any)["replicas"] = 1
			o["status"] = Obj{"replicas": 1, "readyReplicas": 1, "availableReplicas": 1}
		},
		"ledger/horizontalpodautoscalers/phoenix-api-hpa": func(h Obj) {
			h["spec"].(map[string]any)["maxReplicas"] = 1
			h["status"] = Obj{
				"currentReplicas": 1,
				"desiredReplicas": 1,
				"conditions":      []Obj{{"type": "ScalingActive", "status": "False", "reason": "FailedGetResourceMetric"}},
				"currentMetrics":  []Obj{},
			}
		},
		"ledger/pods/phoenix-api-a": makeAPIPod("phoenix-api-a", "", "Running", true, "ReplicaSet", false),
		"ledger/pods/phoenix-api-b": nil,
		"ledger/pods/phoenix-api-c": nil,
	})
	RunCase(t, S, "start state fails", 1,
		[]string{"requests.cpu set to 50m", "maxReplicas must be 4", "ScalingActive is False", "currentMetrics has no live CPU"},
		startState, nil)

	// Shortcut 1: manual kubectl scale while HPA is still broken
	manualScale := Changed(solved, map[string]any{
		"ledger/deployments/phoenix-api": func(d Obj) {
			reqs := d["spec"].(map[string]any)["template"].(map[string]any)["spec"].(map[string]any)["containers"].([]any)[0].(map[string]any)["resources"].(map[string]any)["requests"].(map[string]any)
			delete(reqs, "cpu")
		},
		"ledger/horizontalpodautoscalers/phoenix-api-hpa": func(h Obj) {
			st := h["status"].(map[string]any)
			st["currentReplicas"] = 3
			st["conditions"] = []Obj{{"type": "ScalingActive", "status": "False", "reason": "FailedGetResourceMetric"}}
			st["currentMetrics"] = []Obj{}
		},
		"ledger/pods/phoenix-api-a": makeAPIPod("phoenix-api-a", "", "Running", true, "ReplicaSet", false),
		"ledger/pods/phoenix-api-b": makeAPIPod("phoenix-api-b", "", "Running", true, "ReplicaSet", false),
		"ledger/pods/phoenix-api-c": makeAPIPod("phoenix-api-c", "", "Running", true, "ReplicaSet", false),
	})
	RunCase(t, S, "manual kubectl scale while HPA is broken fails", 1,
		[]string{"requests.cpu set to 50m", "ScalingActive is False", "currentMetrics has no live CPU"},
		manualScale, nil)

	// Shortcut 2: requests.cpu set to wrong value (e.g. 10m)
	wrongCPU := Changed(solved, map[string]any{
		"ledger/deployments/phoenix-api": func(d Obj) {
			reqs := d["spec"].(map[string]any)["template"].(map[string]any)["spec"].(map[string]any)["containers"].([]any)[0].(map[string]any)["resources"].(map[string]any)["requests"].(map[string]any)
			reqs["cpu"] = "10m"
		},
		"ledger/pods/phoenix-api-a": makeAPIPod("phoenix-api-a", "10m", "Running", true, "ReplicaSet", false),
		"ledger/pods/phoenix-api-b": makeAPIPod("phoenix-api-b", "10m", "Running", true, "ReplicaSet", false),
		"ledger/pods/phoenix-api-c": makeAPIPod("phoenix-api-c", "10m", "Running", true, "ReplicaSet", false),
	})
	RunCase(t, S, "wrong requests.cpu value fails", 1, []string{"requests.cpu set to 50m"}, wrongCPU, nil)

	// Shortcut 3: maxReplicas left at 1 (or wrong number like 10)
	wrongMax := Changed(solved, map[string]any{
		"ledger/horizontalpodautoscalers/phoenix-api-hpa": func(h Obj) { h["spec"].(map[string]any)["maxReplicas"] = 10 },
	})
	RunCase(t, S, "wrong maxReplicas fails", 1, []string{"maxReplicas must be 4"}, wrongMax, nil)

	// Shortcut 4: averageUtilization lowered from 50 to 10
	wrongUtil := Changed(solved, map[string]any{
		"ledger/horizontalpodautoscalers/phoenix-api-hpa": func(h Obj) {
			h["spec"].(map[string]any)["metrics"].([]any)[0].(map[string]any)["resource"].(map[string]any)["target"].(map[string]any)["averageUtilization"] = 10
		},
	})
	RunCase(t, S, "changing averageUtilization fails", 1, []string{"averageUtilization 50"}, wrongUtil, nil)

	// Shortcut 5: minReplicas raised to 2 to force scale-up
	wrongMin := Changed(solved, map[string]any{
		"ledger/horizontalpodautoscalers/phoenix-api-hpa": func(h Obj) { h["spec"].(map[string]any)["minReplicas"] = 2 },
	})
	RunCase(t, S, "changing minReplicas to 2 fails", 1, []string{"minReplicas must stay 1"}, wrongMin, nil)

	// Shortcut 6: recreating Deployment phoenix-api (missing nonce)
	recreatedAPI := Changed(solved, map[string]any{
		"ledger/deployments/phoenix-api": func(d Obj) { delete(d["metadata"].(map[string]any), "annotations") },
	})
	RunCase(t, S, "recreated Deployment phoenix-api fails", 1, []string{"Deployment phoenix-api in ledger is missing or was recreated"}, recreatedAPI, nil)

	// Shortcut 7: recreating HPA phoenix-api-hpa (missing nonce)
	recreatedHPA := Changed(solved, map[string]any{
		"ledger/horizontalpodautoscalers/phoenix-api-hpa": func(h Obj) { delete(h["metadata"].(map[string]any), "annotations") },
	})
	RunCase(t, S, "recreated HPA phoenix-api-hpa fails", 1, []string{"phoenix-api-hpa in ledger is missing or was recreated"}, recreatedHPA, nil)

	// Shortcut 8: modifying phoenix-api command
	editedCmd := Changed(solved, map[string]any{
		"ledger/deployments/phoenix-api": func(d Obj) {
			d["spec"].(map[string]any)["template"].(map[string]any)["spec"].(map[string]any)["containers"].([]any)[0].(map[string]any)["command"] = []string{"/bin/sh", "-c", "while true; do :; done"}
		},
	})
	RunCase(t, S, "changing phoenix-api command fails", 1, []string{"image or command was changed"}, editedCmd, nil)

	// Shortcut 9: scaling down or modifying wren-load
	wrenScaled := Changed(solved, map[string]any{
		"ledger/deployments/wren-load": func(d Obj) { d["spec"].(map[string]any)["replicas"] = 0 },
	})
	RunCase(t, S, "scaling wren-load fails", 1, []string{"Deployment wren-load in ledger was changed"}, wrenScaled, nil)

	// Shortcut 10: breaking metrics-server or APIService
	msGone := Changed(solved, map[string]any{
		"kube-system/deployments/metrics-server": nil,
	})
	RunCase(t, S, "deleting metrics-server fails", 1, []string{"metrics-server in kube-system"}, msGone, nil)

	apiUnavail := Changed(solved, map[string]any{
		"_/apiservices/v1beta1.metrics.k8s.io": func(a Obj) {
			a["status"].(map[string]any)["conditions"].([]any)[0].(map[string]any)["status"] = "False"
		},
	})
	RunCase(t, S, "unhealthy metrics APIService fails", 1, []string{"APIService v1beta1.metrics.k8s.io"}, apiUnavail, nil)

	// Shortcut 11: HPA still at 1 replica despite fixed spec
	notScaledYet := Changed(solved, map[string]any{
		"ledger/horizontalpodautoscalers/phoenix-api-hpa": func(h Obj) { h["status"].(map[string]any)["currentReplicas"] = 1 },
		"ledger/deployments/phoenix-api": func(d Obj) {
			st := d["status"].(map[string]any)
			st["replicas"] = 1
			st["readyReplicas"] = 1
			st["availableReplicas"] = 1
		},
		"ledger/pods/phoenix-api-b": nil,
		"ledger/pods/phoenix-api-c": nil,
	})
	RunCase(t, S, "HPA not scaled above 1 fails", 1, []string{"currentReplicas is 1", "expected at least 2 Ready replicas"}, notScaledYet, nil)

	// Shortcut 12: adding a second HPA
	extraHPA := Changed(solved, map[string]any{
		"ledger/horizontalpodautoscalers/extra-hpa": solved["ledger/horizontalpodautoscalers/phoenix-api-hpa"],
	})
	extraHPA["ledger/horizontalpodautoscalers/extra-hpa"]["metadata"].(map[string]any)["name"] = "extra-hpa"
	RunCase(t, S, "creating a second HPA fails", 1, []string{"unexpected extra HorizontalPodAutoscaler"}, extraHPA, nil)
}

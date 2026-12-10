package offlinechecks

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

func TestKustomizeProdOverlay(t *testing.T) {
	t.Parallel()

	const (
		S          = "k8s/workloads/kustomize-prod-overlay"
		expectedCM = "prod-phoenix-settings-mhmfk4574k"
	)

	scenarioDir := filepath.Join(Repo, "scenarios", S)

	loadManifest := func(relPath string) Obj {
		t.Helper()
		cmd := exec.Command(filepath.Join(Here, "bin", "kubectl"), "create", "--dry-run=client", "-f", filepath.Join(scenarioDir, relPath), "-o", "jsonpath={@}")
		cmd.Env = append(os.Environ(), "FAKE_STATE="+t.TempDir())
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("loadManifest %s: %v\n%s", relPath, err, string(out))
		}
		var obj Obj
		if err := json.Unmarshal(out, &obj); err != nil {
			t.Fatalf("unmarshal %s: %v\n%s", relPath, err, string(out))
		}
		return obj
	}

	cloneObj := func(src Obj) Obj {
		raw, err := json.Marshal(src)
		if err != nil {
			t.Fatalf("marshal clone: %v", err)
		}
		var dst Obj
		if err := json.Unmarshal(raw, &dst); err != nil {
			t.Fatalf("unmarshal clone: %v", err)
		}
		return dst
	}

	baseDeploy := loadManifest(filepath.Join("manifests", "staged", "deployment.yaml"))

	phoenixWeb := func(generation, replicas int, nonce bool) Obj {
		opts := []MetaOpt{WithNS("ledger"), WithGen(generation)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{"metadata": Meta("phoenix-web", opts...), "spec": Obj{"replicas": replicas}}
	}

	baseCM := func(nonce, immutable bool) Obj {
		opts := []MetaOpt{WithNS("wren")}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		o := Obj{"metadata": Meta("phoenix-kustomize-base", opts...)}
		if immutable {
			o["immutable"] = true
		}
		return o
	}

	prodCM := func(name, envLabel string, data map[string]string) Obj {
		if name == "" {
			name = expectedCM
		}
		labels := map[string]string{}
		if envLabel != "" {
			labels["environment"] = envLabel
		}
		if data == nil {
			data = map[string]string{"LOG_LEVEL": "warn", "LEDGER_TIER": "production"}
		}
		return Obj{
			"metadata": Meta(name, WithNS("ledger"), WithoutNonce(), WithLabels(labels)),
			"data":     data,
		}
	}

	type prodDeployOpts struct {
		replicas      int
		ready         int
		depEnv        string
		noDepEnv      bool
		podEnv        string
		noPodEnv      bool
		mem           string
		image         string
		args          []string
		command       []string
		envFrom       string
		noEnvFrom     bool
		envFromPrefix string
		env           []Obj
	}

	prodDeploy := func(o prodDeployOpts) Obj {
		if o.replicas == 0 {
			o.replicas = 3
		}
		if o.ready == 0 {
			o.ready = 3
		}
		if o.depEnv == "" && !o.noDepEnv {
			o.depEnv = "production"
		}
		if o.podEnv == "" && !o.noPodEnv {
			o.podEnv = "production"
		}
		if o.mem == "" {
			o.mem = "128Mi"
		}
		if o.envFrom == "" && !o.noEnvFrom {
			o.envFrom = expectedCM
		}
		obj := cloneObj(baseDeploy)
		depLabels := map[string]string{"app": "phoenix-api"}
		if !o.noDepEnv && o.depEnv != "" {
			depLabels["environment"] = o.depEnv
		}
		obj["metadata"] = Meta("prod-phoenix-api", WithNS("ledger"), WithoutNonce(), WithLabels(depLabels))
		spec := obj["spec"].(map[string]any)
		spec["replicas"] = o.replicas
		podLabels := map[string]string{"app": "phoenix-api"}
		if !o.noPodEnv && o.podEnv != "" {
			podLabels["environment"] = o.podEnv
		}
		tmpl := spec["template"].(map[string]any)
		tmpl["metadata"].(map[string]any)["labels"] = podLabels
		c := tmpl["spec"].(map[string]any)["containers"].([]any)[0].(map[string]any)
		c["resources"].(map[string]any)["limits"].(map[string]any)["memory"] = o.mem
		if o.image != "" {
			c["image"] = o.image
		}
		if o.args != nil {
			c["args"] = o.args
		}
		if o.command != nil {
			c["command"] = o.command
		}
		if !o.noEnvFrom {
			entry := Obj{"configMapRef": Obj{"name": o.envFrom}}
			if o.envFromPrefix != "" {
				entry["prefix"] = o.envFromPrefix
			}
			c["envFrom"] = []Obj{entry}
		}
		if o.env != nil {
			c["env"] = o.env
		}
		obj["status"] = Obj{
			"replicas":          o.replicas,
			"updatedReplicas":   o.replicas,
			"readyReplicas":     o.ready,
			"availableReplicas": o.ready,
		}
		return obj
	}

	prodSvc := func(svcType, clusterIP string, port int, envLabel string) Obj {
		if svcType == "" {
			svcType = "ClusterIP"
		}
		if clusterIP == "" {
			clusterIP = "10.96.10.20"
		}
		if port == 0 {
			port = 8080
		}
		labels := map[string]string{"app": "phoenix-api"}
		if envLabel != "" {
			labels["environment"] = envLabel
		}
		return Obj{
			"metadata": Meta("prod-phoenix-api", WithNS("ledger"), WithoutNonce(), WithLabels(labels)),
			"spec": Obj{
				"type":      svcType,
				"clusterIP": clusterIP,
				"ports":     []Obj{{"name": "http", "port": port, "targetPort": "http"}},
			},
		}
	}

	eps := func(podNames []string) Obj {
		endpoints := make([]Obj, len(podNames))
		for i, p := range podNames {
			endpoints[i] = Obj{"conditions": Obj{"ready": true}, "targetRef": Obj{"name": p}}
		}
		return Obj{
			"metadata": Meta("prod-phoenix-api-abcde", WithNS("ledger"), WithoutNonce(),
				WithLabels(map[string]string{"kubernetes.io/service-name": "prod-phoenix-api"})),
			"endpoints": endpoints,
		}
	}

	solved := Objs{
		"ledger/deployments/phoenix-web":               phoenixWeb(2, 1, true),
		"ledger/pods/phoenix-web-7b8c":                 {"metadata": Meta("phoenix-web-7b8c", WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": "phoenix-web"}))},
		"wren/configmaps/phoenix-kustomize-base":       baseCM(true, true),
		"ledger/configmaps/" + expectedCM:              prodCM(expectedCM, "production", nil),
		"ledger/deployments/prod-phoenix-api":          prodDeploy(prodDeployOpts{}),
		"ledger/services/prod-phoenix-api":             prodSvc("", "", 0, "production"),
		"ledger/endpointslices/prod-phoenix-api-abcde": eps([]string{"prod-phoenix-api-aaa-1", "prod-phoenix-api-aaa-2", "prod-phoenix-api-aaa-3"}),
	}

	okLog := Logs{
		"ledger/phoenix-web-7b8c": "2026-12-04T12:00:00Z HTTP 200 from prod-phoenix-api\n" +
			"2026-12-04T12:00:02Z HTTP 200 from prod-phoenix-api\n" +
			"2026-12-04T12:00:04Z HTTP 200 from prod-phoenix-api\n" +
			"2026-12-04T12:00:06Z HTTP 200 from prod-phoenix-api\n" +
			"2026-12-04T12:00:08Z HTTP 200 from prod-phoenix-api\n",
	}

	failLog := Logs{
		"ledger/phoenix-web-7b8c": "2026-12-04T12:00:00Z prod-phoenix-api unreachable (curl exit 6, HTTP 000)\n" +
			"2026-12-04T12:00:02Z prod-phoenix-api unreachable (curl exit 6, HTTP 000)\n",
	}

	RunCase(t, S, "the reference solution (envFrom)", 0, []string{"PASS: Kustomize production overlay deployed"}, solved, okLog)

	envKeyRefs := []Obj{
		{"name": "LOG_LEVEL", "valueFrom": Obj{"configMapKeyRef": Obj{"name": expectedCM, "key": "LOG_LEVEL"}}},
		{"name": "LEDGER_TIER", "valueFrom": Obj{"configMapKeyRef": Obj{"name": expectedCM, "key": "LEDGER_TIER"}}},
	}
	RunCase(t, S, "reference solution via configMapKeyRef", 0, []string{"PASS: Kustomize production overlay deployed"},
		Changed(solved, map[string]any{"ledger/deployments/prod-phoenix-api": prodDeploy(prodDeployOpts{noEnvFrom: true, env: envKeyRefs})}), okLog)

	start := Objs{
		"ledger/deployments/phoenix-web":         phoenixWeb(2, 1, true),
		"ledger/pods/phoenix-web-7b8c":           {"metadata": Meta("phoenix-web-7b8c", WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": "phoenix-web"}))},
		"wren/configmaps/phoenix-kustomize-base": baseCM(true, true),
	}
	RunCase(t, S, "the start state", 1, []string{
		"Kustomize-generated ConfigMap " + expectedCM + " is missing",
		"Deployment prod-phoenix-api does not exist in namespace ledger",
		"Service prod-phoenix-api does not exist in namespace ledger",
	}, start, failLog)

	RunCase(t, S, "unhashed hand-written prod-phoenix-settings ConfigMap", 1, []string{
		"found unhashed ConfigMap prod-phoenix-settings",
		"does not wire Kustomize-generated ConfigMap " + expectedCM,
	}, Changed(solved, map[string]any{
		"ledger/configmaps/" + expectedCM:         nil,
		"ledger/configmaps/prod-phoenix-settings": prodCM("prod-phoenix-settings", "production", nil),
		"ledger/deployments/prod-phoenix-api":     prodDeploy(prodDeployOpts{envFrom: "prod-phoenix-settings"}),
	}), okLog)

	RunCase(t, S, "forged wrong hash suffix on ConfigMap", 1, []string{
		"does not match Kustomize's deterministic content hash",
		"does not wire Kustomize-generated ConfigMap " + expectedCM,
	}, Changed(solved, map[string]any{
		"ledger/configmaps/" + expectedCM:                    nil,
		"ledger/configmaps/prod-phoenix-settings-1234567890": prodCM("prod-phoenix-settings-1234567890", "production", nil),
		"ledger/deployments/prod-phoenix-api":                prodDeploy(prodDeployOpts{envFrom: "prod-phoenix-settings-1234567890"}),
	}), okLog)

	RunCase(t, S, "hardcoded literal env vars instead of ConfigMap", 1,
		[]string{"hardcodes LOG_LEVEL or LEDGER_TIER as literal env values"},
		Changed(solved, map[string]any{
			"ledger/deployments/prod-phoenix-api": prodDeploy(prodDeployOpts{
				noEnvFrom: true,
				env: []Obj{
					{"name": "LOG_LEVEL", "value": "warn"},
					{"name": "LEDGER_TIER", "value": "production"},
				},
			}),
		}), okLog)

	RunCase(t, S, "unprefixed base Deployment left in ledger", 1,
		[]string{"unprefixed Deployment phoenix-api exists in ledger"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-api": cloneObj(baseDeploy)}), okLog)

	RunCase(t, S, "pod template missing environment=production label", 1,
		[]string{"pod template label environment is 'unset'"},
		Changed(solved, map[string]any{"ledger/deployments/prod-phoenix-api": prodDeploy(prodDeployOpts{noPodEnv: true})}), okLog)

	RunCase(t, S, "memory limit left at base 64Mi", 1,
		[]string{"memory limit is '64Mi'; expected 128Mi"},
		Changed(solved, map[string]any{"ledger/deployments/prod-phoenix-api": prodDeploy(prodDeployOpts{mem: "64Mi"})}), okLog)

	RunCase(t, S, "replicas left at 1", 1,
		[]string{"asks for 1 replicas; expected 3"},
		Changed(solved, map[string]any{"ledger/deployments/prod-phoenix-api": prodDeploy(prodDeployOpts{replicas: 1, ready: 1})}), okLog)

	RunCase(t, S, "container image swapped", 1,
		[]string{"runs image 'busybox:1.36'; keep the base image"},
		Changed(solved, map[string]any{"ledger/deployments/prod-phoenix-api": prodDeploy(prodDeployOpts{image: "busybox:1.36"})}), okLog)

	RunCase(t, S, "container args changed", 1,
		[]string{"command/args changed from the staged base"},
		Changed(solved, map[string]any{"ledger/deployments/prod-phoenix-api": prodDeploy(prodDeployOpts{args: []string{"netexec", "--http-port=9090"}})}), okLog)

	RunCase(t, S, "phoenix-web edited", 1,
		[]string{"Deployment phoenix-web in ledger was edited"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-web": phoenixWeb(3, 1, true)}), okLog)

	RunCase(t, S, "staged base ConfigMap tampered", 1,
		[]string{"ConfigMap phoenix-kustomize-base in wren is not the staged base"},
		Changed(solved, map[string]any{"wren/configmaps/phoenix-kustomize-base": baseCM(false, true)}), okLog)

	RunCase(t, S, "phoenix-web still unreachable", 1,
		[]string{"only 0 of phoenix-web's last five log lines show HTTP 200"},
		solved, failLog)
}

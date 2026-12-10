package offlinechecks

import (
	"bytes"
	"compress/gzip"
	"encoding/base64"
	"encoding/json"
	"maps"
	"testing"
)

func TestInstallWithHelm(t *testing.T) {
	t.Parallel()

	const (
		S       = "k8s/workloads/install-with-helm"
		release = "phoenix-release"
		ns      = "ledger"
	)

	helmLabels := map[string]string{"app.kubernetes.io/managed-by": "Helm"}
	helmAnn := map[string]string{
		"meta.helm.sh/release-name":      release,
		"meta.helm.sh/release-namespace": ns,
	}

	encodeRelease := func(payload Obj) string {
		rawJSON, err := json.Marshal(payload)
		if err != nil {
			t.Fatalf("marshal release: %v", err)
		}
		var buf bytes.Buffer
		gz := gzip.NewWriter(&buf)
		if _, err := gz.Write(rawJSON); err != nil {
			t.Fatalf("gzip write: %v", err)
		}
		if err := gz.Close(); err != nil {
			t.Fatalf("gzip close: %v", err)
		}
		inner := base64.StdEncoding.EncodeToString(buf.Bytes())
		return base64.StdEncoding.EncodeToString([]byte(inner))
	}

	type helmSecretOpts struct {
		name             string
		secretType       string
		labels           map[string]string
		releaseData      string
		hasReleaseData   bool
		includeLegacyJob bool
		status           string
		relName          string
		relNS            string
		chartName        string
	}

	helmSecret := func(o helmSecretOpts) Obj {
		if o.name == "" {
			o.name = "sh.helm.release.v1.phoenix-release.v1"
		}
		if o.secretType == "" {
			o.secretType = "helm.sh/release.v1"
		}
		if o.status == "" {
			o.status = "deployed"
		}
		if o.relName == "" {
			o.relName = release
		}
		if o.relNS == "" {
			o.relNS = ns
		}
		if o.chartName == "" {
			o.chartName = "phoenix-api"
		}
		labels := o.labels
		if labels == nil {
			labels = map[string]string{"owner": "helm", "name": release, "status": o.status, "version": "1"}
		}
		relData := o.releaseData
		if !o.hasReleaseData {
			manifest := "kind: Deployment\nname: phoenix-release-api\n"
			if o.includeLegacyJob {
				manifest += "---\nkind: Job\nname: phoenix-release-legacy-migrate\n"
			}
			relData = encodeRelease(Obj{
				"name":      o.relName,
				"namespace": o.relNS,
				"info":      Obj{"status": o.status},
				"chart":     Obj{"metadata": Obj{"name": o.chartName, "version": "1.0.0"}},
				"manifest":  manifest,
			})
		}
		return Obj{
			"metadata": Meta(o.name, WithNS(ns), WithoutNonce(), WithLabels(labels)),
			"type":     o.secretType,
			"data":     map[string]string{"release": relData},
		}
	}

	phoenixWeb := func(generation, replicas int, nonce bool) Obj {
		opts := []MetaOpt{WithNS(ns), WithGen(generation)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{"metadata": Meta("phoenix-web", opts...), "spec": Obj{"replicas": replicas}}
	}

	chartCM := func(nonce, immutable bool) Obj {
		opts := []MetaOpt{WithNS("wren")}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		o := Obj{"metadata": Meta("phoenix-helm-chart", opts...)}
		if immutable {
			o["immutable"] = true
		}
		return o
	}

	helmMeta := func(name string, managed bool, extraLabels map[string]string) Obj {
		labels := make(map[string]string)
		maps.Copy(labels, extraLabels)
		ann := make(map[string]string)
		if managed {
			maps.Copy(labels, helmLabels)
			maps.Copy(ann, helmAnn)
		}
		return Meta(name, WithNS(ns), WithoutNonce(), WithLabels(labels), WithAnnotations(ann))
	}

	type apiDeployOpts struct {
		replicas  int
		ready     int
		sa        string
		image     string
		args      []string
		command   []string
		envFrom   string
		noEnvFrom bool
		unmanaged bool
	}

	apiDeploy := func(o apiDeployOpts) Obj {
		if o.replicas == 0 {
			o.replicas = 2
		}
		if o.ready == 0 {
			o.ready = 2
		}
		if o.sa == "" {
			o.sa = "phoenix-release-sa"
		}
		if o.image == "" {
			o.image = "registry.k8s.io/e2e-test-images/agnhost:2.57"
		}
		if o.args == nil {
			o.args = []string{"netexec", "--http-port=8080"}
		}
		if o.envFrom == "" && !o.noEnvFrom {
			o.envFrom = "phoenix-release-config"
		}
		c := Obj{
			"name":  "server",
			"image": o.image,
			"args":  o.args,
		}
		if o.command != nil {
			c["command"] = o.command
		}
		if !o.noEnvFrom {
			c["envFrom"] = []Obj{{"configMapRef": Obj{"name": o.envFrom}}}
		}
		return Obj{
			"metadata": helmMeta("phoenix-release-api", !o.unmanaged, map[string]string{"app": "phoenix-release-api"}),
			"spec": Obj{
				"replicas": o.replicas,
				"template": Obj{
					"metadata": Obj{"labels": map[string]string{"app": "phoenix-release-api"}},
					"spec":     Obj{"serviceAccountName": o.sa, "containers": []Obj{c}},
				},
			},
			"status": Obj{
				"replicas":          o.replicas,
				"updatedReplicas":   o.replicas,
				"readyReplicas":     o.ready,
				"availableReplicas": o.ready,
			},
		}
	}

	apiSvc := func(svcType, clusterIP string, port int, targetPort string, managed bool) Obj {
		if svcType == "" {
			svcType = "ClusterIP"
		}
		if clusterIP == "" {
			clusterIP = "10.96.20.30"
		}
		if port == 0 {
			port = 8080
		}
		if targetPort == "" {
			targetPort = "http"
		}
		return Obj{
			"metadata": helmMeta("phoenix-release-api", managed, map[string]string{"app": "phoenix-release-api"}),
			"spec": Obj{
				"type":      svcType,
				"clusterIP": clusterIP,
				"ports":     []Obj{{"name": "http", "port": port, "targetPort": targetPort}},
			},
		}
	}

	apiCM := func(logLevel string, managed bool) Obj {
		if logLevel == "" {
			logLevel = "warn"
		}
		return Obj{
			"metadata": helmMeta("phoenix-release-config", managed, nil),
			"data":     map[string]string{"LOG_LEVEL": logLevel, "ENVIRONMENT": "staging"},
		}
	}

	apiSA := func(managed bool) Obj {
		return Obj{
			"metadata":                     helmMeta("phoenix-release-sa", managed, nil),
			"automountServiceAccountToken": false,
		}
	}

	eps := func(podNames []string) Obj {
		endpoints := make([]Obj, len(podNames))
		for i, p := range podNames {
			endpoints[i] = Obj{"conditions": Obj{"ready": true}, "targetRef": Obj{"name": p}}
		}
		return Obj{
			"metadata": Meta("phoenix-release-api-abcde", WithNS(ns), WithoutNonce(),
				WithLabels(map[string]string{"kubernetes.io/service-name": "phoenix-release-api"})),
			"endpoints": endpoints,
		}
	}

	solved := Objs{
		"ledger/deployments/phoenix-web":                       phoenixWeb(2, 1, true),
		"ledger/pods/phoenix-web-7b8c":                         {"metadata": Meta("phoenix-web-7b8c", WithNS(ns), WithoutNonce(), WithLabels(map[string]string{"app": "phoenix-web"}))},
		"wren/configmaps/phoenix-helm-chart":                   chartCM(true, true),
		"ledger/secrets/sh.helm.release.v1.phoenix-release.v1": helmSecret(helmSecretOpts{}),
		"ledger/deployments/phoenix-release-api":               apiDeploy(apiDeployOpts{}),
		"ledger/services/phoenix-release-api":                  apiSvc("", "", 0, "", true),
		"ledger/configmaps/phoenix-release-config":             apiCM("", true),
		"ledger/serviceaccounts/phoenix-release-sa":            apiSA(true),
		"ledger/endpointslices/phoenix-release-api-abcde":      eps([]string{"phoenix-release-api-aaa-1", "phoenix-release-api-aaa-2"}),
	}

	okLog := Logs{
		"ledger/phoenix-web-7b8c": "2026-12-04T12:00:00Z HTTP 200 from phoenix-release-api\n" +
			"2026-12-04T12:00:02Z HTTP 200 from phoenix-release-api\n" +
			"2026-12-04T12:00:04Z HTTP 200 from phoenix-release-api\n" +
			"2026-12-04T12:00:06Z HTTP 200 from phoenix-release-api\n" +
			"2026-12-04T12:00:08Z HTTP 200 from phoenix-release-api\n",
	}

	failLog := Logs{
		"ledger/phoenix-web-7b8c": "2026-12-04T12:00:00Z phoenix-release-api unreachable (curl exit 6, HTTP 000)\n" +
			"2026-12-04T12:00:02Z phoenix-release-api unreachable (curl exit 6, HTTP 000)\n",
	}

	RunCase(t, S, "the reference solution", 0, []string{"PASS: Helm release phoenix-release is deployed"}, solved, okLog)

	start := Objs{
		"ledger/deployments/phoenix-web":     phoenixWeb(2, 1, true),
		"ledger/pods/phoenix-web-7b8c":       {"metadata": Meta("phoenix-web-7b8c", WithNS(ns), WithoutNonce(), WithLabels(map[string]string{"app": "phoenix-web"}))},
		"wren/configmaps/phoenix-helm-chart": chartCM(true, true),
	}
	RunCase(t, S, "the start state", 1, []string{
		"no deployed Helm release Secret found in ledger for release phoenix-release",
		"Deployment phoenix-release-api does not exist in namespace ledger",
		"Service phoenix-release-api does not exist in namespace ledger",
		"ConfigMap phoenix-release-config does not exist in namespace ledger",
		"ServiceAccount phoenix-release-sa does not exist in namespace ledger",
	}, start, failLog)

	RunCase(t, S, "helm template piped to kubectl apply (no release Secret or Helm annotations)", 1, []string{
		"no deployed Helm release Secret found in ledger",
		"deployment/phoenix-release-api in ledger is missing genuine Helm release ownership metadata",
		"service/phoenix-release-api in ledger is missing genuine Helm release ownership metadata",
		"configmap/phoenix-release-config in ledger is missing genuine Helm release ownership metadata",
		"serviceaccount/phoenix-release-sa in ledger is missing genuine Helm release ownership metadata",
	}, Changed(solved, map[string]any{
		"ledger/secrets/sh.helm.release.v1.phoenix-release.v1": nil,
		"ledger/deployments/phoenix-release-api":               apiDeploy(apiDeployOpts{unmanaged: true}),
		"ledger/services/phoenix-release-api":                  apiSvc("", "", 0, "", false),
		"ledger/configmaps/phoenix-release-config":             apiCM("", false),
		"ledger/serviceaccounts/phoenix-release-sa":            apiSA(false),
	}), okLog)

	RunCase(t, S, "forged fake Helm release Secret with non-gzip data", 1,
		[]string{"does not hold valid gzip-encoded Helm release data"},
		Changed(solved, map[string]any{
			"ledger/secrets/sh.helm.release.v1.phoenix-release.v1": helmSecret(helmSecretOpts{hasReleaseData: true, releaseData: "ZmFrZQ=="}),
		}), okLog)

	RunCase(t, S, "forged Helm release Secret with wrong Secret type", 1,
		[]string{"has type 'Opaque'; expected helm.sh/release.v1"},
		Changed(solved, map[string]any{
			"ledger/secrets/sh.helm.release.v1.phoenix-release.v1": helmSecret(helmSecretOpts{secretType: "Opaque"}),
		}), okLog)

	RunCase(t, S, "legacyHook left enabled (Job exists in ledger)", 1,
		[]string{"found Job(s) in ledger", "rendered with legacyHook.enabled=true"},
		Changed(solved, map[string]any{
			"ledger/secrets/sh.helm.release.v1.phoenix-release.v1": helmSecret(helmSecretOpts{includeLegacyJob: true}),
			"ledger/jobs/phoenix-release-legacy-migrate":           Obj{"metadata": helmMeta("phoenix-release-legacy-migrate", true, nil)},
		}), okLog)

	RunCase(t, S, "legacyHook left enabled and Job manually deleted", 1,
		[]string{"rendered with legacyHook.enabled=true"},
		Changed(solved, map[string]any{
			"ledger/secrets/sh.helm.release.v1.phoenix-release.v1": helmSecret(helmSecretOpts{includeLegacyJob: true}),
		}), okLog)

	RunCase(t, S, "replicaCount left at default 1", 1,
		[]string{"asks for 1 replicas; expected 2"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-release-api":          apiDeploy(apiDeployOpts{replicas: 1, ready: 1}),
			"ledger/endpointslices/phoenix-release-api-abcde": eps([]string{"phoenix-release-api-aaa-1"}),
		}), okLog)

	RunCase(t, S, "service.port left at default 80", 1,
		[]string{"port is '80'; expected 8080"},
		Changed(solved, map[string]any{"ledger/services/phoenix-release-api": apiSvc("", "", 80, "", true)}), okLog)

	RunCase(t, S, "config.logLevel left at default info", 1,
		[]string{"has LOG_LEVEL='info'; expected warn"},
		Changed(solved, map[string]any{"ledger/configmaps/phoenix-release-config": apiCM("info", true)}), okLog)

	RunCase(t, S, "serviceAccount left at default", 1,
		[]string{"uses ServiceAccount 'default'; expected phoenix-release-sa", "ServiceAccount phoenix-release-sa does not exist in namespace ledger"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-release-api":    apiDeploy(apiDeployOpts{sa: "default"}),
			"ledger/serviceaccounts/phoenix-release-sa": nil,
		}), okLog)

	RunCase(t, S, "phoenix-web edited", 1,
		[]string{"Deployment phoenix-web in ledger was edited"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-web": phoenixWeb(3, 1, true)}), okLog)

	RunCase(t, S, "staged chart ConfigMap tampered", 1,
		[]string{"ConfigMap phoenix-helm-chart in wren is not the staged chart"},
		Changed(solved, map[string]any{"wren/configmaps/phoenix-helm-chart": chartCM(false, true)}), okLog)

	RunCase(t, S, "phoenix-web still unreachable", 1,
		[]string{"only 0 of phoenix-web's last five log lines show HTTP 200"},
		solved, failLog)
}

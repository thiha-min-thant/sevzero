package offlinechecks

import (
	"fmt"
	"strings"
	"testing"
)

func TestBuildAndPushImage(t *testing.T) {
	t.Parallel()

	const (
		S           = "k8s/workloads/build-and-push-image"
		img         = "localhost:30500/phoenix-banner:1.4.0"
		imgDigest   = "localhost:30500/phoenix-banner:1.4.0@sha256:71b260bf3c03675e83b30ecf19ff3f5571d335a4759c6f77a5fa6223a6bd4f1a"
		cfgDigest   = "sha256:9561c60fd3e2337c351e2a029e67d7d16f58ad75031b9a2c2b00f6b7ae24f365"
		childDigest = "sha256:1111111111111111111111111111111111111111111111111111111111111111"
		tagsOK      = `{"name":"phoenix-banner","tags":["1.4.0"]}`
		manifestOK  = `{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"` + cfgDigest + `"}}`
		indexOK     = `{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"` + childDigest + `"}]}`
		cfgOK       = `{"config":{"Entrypoint":["/usr/local/bin/banner.sh"],"Env":["PATH=/usr/bin:/bin","LEDGER_SERVICE=phoenix-banner"],"Labels":{"org.opencontainers.image.version":"1.4.0"},"User":"10001"}}`
	)

	type tableOpts struct {
		tags          string
		manifest      string
		cfg           string
		uid           string
		childManifest string
	}
	makeTable := func(o tableOpts) string {
		if o.tags == "" {
			o.tags = tagsOK
		}
		if o.manifest == "" {
			o.manifest = manifestOK
		}
		if o.cfg == "" {
			o.cfg = cfgOK
		}
		if o.uid == "" {
			o.uid = "10001"
		}
		lines := []string{
			fmt.Sprintf("exec phoenix-web-1*tags/list*\t%s", o.tags),
			fmt.Sprintf("exec phoenix-web-1*manifests/1.4.0*\t%s", o.manifest),
			fmt.Sprintf("exec phoenix-web-1*blobs/%s*\t%s", cfgDigest, o.cfg),
			fmt.Sprintf("exec phoenix-banner-1*/proc/1/status*\tUid:    %s %s %s %s", o.uid, o.uid, o.uid, o.uid),
		}
		if o.childManifest != "" {
			lines = append(lines, fmt.Sprintf("exec phoenix-web-1*manifests/%s*\t%s", childDigest, o.childManifest))
		}
		return strings.Join(lines, "\n") + "\n"
	}

	deployCollateral := func(name, ns string, generation, replicas int, nonce bool) Obj {
		opts := []MetaOpt{WithNS(ns), WithGen(generation)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"spec":     Obj{"replicas": replicas},
			"status": Obj{
				"replicas":          replicas,
				"updatedReplicas":   replicas,
				"readyReplicas":     replicas,
				"availableReplicas": replicas,
			},
		}
	}

	boolPtr := func(b bool) *bool { return &b }

	type bannerOpts struct {
		image      string
		replicas   int
		cmd        []string
		args       []string
		cNonRoot   *bool
		podNonRoot *bool
		ape        *bool
		drop       []string
		ready      int
	}
	defaultBannerOpts := func() bannerOpts {
		return bannerOpts{
			image:    img,
			replicas: 1,
			cNonRoot: boolPtr(true),
			ape:      boolPtr(false),
			drop:     []string{"ALL"},
			ready:    1,
		}
	}
	deployBanner := func(o bannerOpts) Obj {
		sc := Obj{}
		if o.cNonRoot != nil {
			sc["runAsNonRoot"] = *o.cNonRoot
		}
		if o.ape != nil {
			sc["allowPrivilegeEscalation"] = *o.ape
		}
		if len(o.drop) > 0 {
			sc["capabilities"] = Obj{"drop": o.drop}
		}
		c := Obj{"name": "banner", "image": o.image, "securityContext": sc}
		if o.cmd != nil {
			c["command"] = o.cmd
		}
		if o.args != nil {
			c["args"] = o.args
		}
		podSpec := Obj{"containers": []Obj{c}}
		if o.podNonRoot != nil {
			podSpec["securityContext"] = Obj{"runAsNonRoot": *o.podNonRoot}
		}
		return Obj{
			"metadata": Meta("phoenix-banner", WithNS("ledger"), WithoutNonce(), WithGen(1)),
			"spec": Obj{
				"replicas": o.replicas,
				"template": Obj{
					"metadata": Obj{"labels": map[string]string{"app": "phoenix-banner"}},
					"spec":     podSpec,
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

	pod := func(name, ns, app string) Obj {
		return Obj{
			"metadata": Meta(name, WithNS(ns), WithoutNonce(), WithLabels(map[string]string{"app": app})),
			"status":   Obj{"phase": "Running"},
		}
	}

	svcRegistry := func() Obj {
		return Obj{
			"metadata": Meta("wren-registry", WithNS("wren")),
			"spec": Obj{
				"type":  "NodePort",
				"ports": []Obj{{"port": 5000, "nodePort": 30500}},
			},
		}
	}

	svcBanner := func(port int) Obj {
		return Obj{
			"metadata": Meta("phoenix-banner", WithNS("ledger"), WithoutNonce()),
			"spec": Obj{
				"type":      "ClusterIP",
				"clusterIP": "10.96.10.20",
				"ports":     []Obj{{"port": port, "targetPort": 8080}},
			},
		}
	}

	epSlice := func(targets []string) Obj {
		eps := make([]Obj, len(targets))
		for i, target := range targets {
			eps[i] = Obj{
				"conditions": Obj{"ready": true},
				"targetRef":  Obj{"name": target},
			}
		}
		return Obj{
			"metadata":  Meta("phoenix-banner-abcde", WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"kubernetes.io/service-name": "phoenix-banner"})),
			"endpoints": eps,
		}
	}

	cmContext := func(nonce, immutable bool) Obj {
		opts := []MetaOpt{WithNS("wren")}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata":  Meta("phoenix-build-context", opts...),
			"immutable": immutable,
			"data":      map[string]string{"Dockerfile": "FROM quay.io/curl/curl:8.22.0\n", "banner.sh": "#!/bin/sh\n"},
		}
	}

	logsOK := Logs{
		"ledger/phoenix-web-1": strings.Repeat("HTTP 200 from phoenix-banner: phoenix-banner 1.4.0\n", 5),
	}
	logsUnreach := Logs{
		"ledger/phoenix-web-1": strings.Repeat("unreachable phoenix-banner (HTTP 000)\n", 5),
	}

	solved := Objs{
		"wren/deployments/wren-registry":             deployCollateral("wren-registry", "wren", 2, 1, true),
		"wren/services/wren-registry":                svcRegistry(),
		"wren/configmaps/phoenix-build-context":      cmContext(true, true),
		"ledger/deployments/phoenix-web":             deployCollateral("phoenix-web", "ledger", 2, 1, true),
		"ledger/pods/phoenix-web-1":                  pod("phoenix-web-1", "ledger", "phoenix-web"),
		"ledger/deployments/phoenix-banner":          deployBanner(defaultBannerOpts()),
		"ledger/pods/phoenix-banner-1":               pod("phoenix-banner-1", "ledger", "phoenix-banner"),
		"ledger/services/phoenix-banner":             svcBanner(8080),
		"ledger/endpointslices/phoenix-banner-abcde": epSlice([]string{"phoenix-banner-1"}),
	}

	defaultTbl := makeTable(tableOpts{})

	RunCase(t, S, "reference solution", 0, []string{"PASS: phoenix-banner:1.4.0"}, solved, logsOK, WithTable(defaultTbl))

	bo := defaultBannerOpts()
	bo.image = imgDigest
	bo.cNonRoot = nil
	bo.podNonRoot = boolPtr(true)
	RunCase(t, S, "digest-pinned image and pod-level runAsNonRoot", 0, []string{"PASS:"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-banner": deployBanner(bo)}),
		logsOK, WithTable(defaultTbl))

	RunCase(t, S, "OCI image index manifest", 0, []string{"PASS:"},
		solved, logsOK, WithTable(makeTable(tableOpts{manifest: indexOK, childManifest: manifestOK})))

	RunCase(t, S, "start state (nothing built or deployed)", 1,
		[]string{"Deployment phoenix-banner does not exist"},
		Changed(solved, map[string]any{
			"ledger/deployments/phoenix-banner":          nil,
			"ledger/pods/phoenix-banner-1":               nil,
			"ledger/services/phoenix-banner":             nil,
			"ledger/endpointslices/phoenix-banner-abcde": nil,
		}), logsUnreach, WithTable(makeTable(tableOpts{tags: `{"errors":[{"code":"NAME_UNKNOWN"}]}`})))

	RunCase(t, S, "image tag 1.4.0 missing in registry", 1,
		[]string{"image phoenix-banner:1.4.0 was not found in wren-registry"},
		solved, logsOK, WithTable(makeTable(tableOpts{tags: `{"name":"phoenix-banner","tags":["1.0.0"]}`})))

	RunCase(t, S, "image config runs as root (missing USER 10001)", 1,
		[]string{"does not set USER 10001"},
		solved, logsOK, WithTable(makeTable(tableOpts{cfg: strings.ReplaceAll(cfgOK, `"User":"10001"`, `"User":"0"`)})))

	RunCase(t, S, "image config missing ENV LEDGER_SERVICE=phoenix-banner", 1,
		[]string{"does not set ENV LEDGER_SERVICE=phoenix-banner"},
		solved, logsOK, WithTable(makeTable(tableOpts{cfg: strings.ReplaceAll(cfgOK, "LEDGER_SERVICE=phoenix-banner", "FOO=bar")})))

	RunCase(t, S, "image config missing LABEL org.opencontainers.image.version=1.4.0", 1,
		[]string{"does not set LABEL org.opencontainers.image.version=1.4.0"},
		solved, logsOK, WithTable(makeTable(tableOpts{cfg: strings.ReplaceAll(cfgOK, `"1.4.0"`, `"0.1.0"`)})))

	RunCase(t, S, "image config missing ENTRYPOINT or CMD", 1,
		[]string{"does not define an ENTRYPOINT or CMD"},
		solved, logsOK, WithTable(makeTable(tableOpts{cfg: strings.ReplaceAll(cfgOK, `"Entrypoint":["/usr/local/bin/banner.sh"],`, "")})))

	bo = defaultBannerOpts()
	bo.image = "quay.io/curl/curl:8.22.0"
	RunCase(t, S, "Deployment uses base curl image instead of registry image", 1,
		[]string{"expected localhost:30500/phoenix-banner:1.4.0"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-banner": deployBanner(bo)}),
		logsOK, WithTable(defaultTbl))

	bo = defaultBannerOpts()
	bo.cmd = []string{"sh", "-c", "sleep 300"}
	RunCase(t, S, "Deployment overrides container command", 1,
		[]string{"overrides container command/args"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-banner": deployBanner(bo)}),
		logsOK, WithTable(defaultTbl))

	bo = defaultBannerOpts()
	bo.args = []string{"--port=8080"}
	RunCase(t, S, "Deployment overrides container args", 1,
		[]string{"overrides container command/args"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-banner": deployBanner(bo)}),
		logsOK, WithTable(defaultTbl))

	bo = defaultBannerOpts()
	bo.cNonRoot = nil
	bo.podNonRoot = nil
	RunCase(t, S, "Deployment omits runAsNonRoot", 1,
		[]string{"does not set securityContext.runAsNonRoot: true"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-banner": deployBanner(bo)}),
		logsOK, WithTable(defaultTbl))

	bo = defaultBannerOpts()
	bo.ape = nil
	RunCase(t, S, "Deployment omits allowPrivilegeEscalation: false", 1,
		[]string{"does not set securityContext.allowPrivilegeEscalation: false"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-banner": deployBanner(bo)}),
		logsOK, WithTable(defaultTbl))

	bo = defaultBannerOpts()
	bo.drop = []string{"NET_RAW"}
	RunCase(t, S, "Deployment omits capabilities.drop ALL", 1,
		[]string{"does not drop ALL capabilities"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-banner": deployBanner(bo)}),
		logsOK, WithTable(defaultTbl))

	RunCase(t, S, "live pod running as UID 0 instead of 10001", 1,
		[]string{"runs as UID '0'; expected 10001"},
		solved, logsOK, WithTable(makeTable(tableOpts{uid: "0"})))

	RunCase(t, S, "Service phoenix-banner wrong port", 1,
		[]string{"Service phoenix-banner ports are '80'; expected 8080"},
		Changed(solved, map[string]any{"ledger/services/phoenix-banner": svcBanner(80)}),
		logsOK, WithTable(defaultTbl))

	RunCase(t, S, "phoenix-web logs do not show HTTP 200", 1,
		[]string{"last five log lines show HTTP 200"},
		solved, logsUnreach, WithTable(defaultTbl))

	RunCase(t, S, "collateral ConfigMap phoenix-build-context recreated", 1,
		[]string{"ConfigMap phoenix-build-context in wren is not the staged context"},
		Changed(solved, map[string]any{"wren/configmaps/phoenix-build-context": cmContext(false, true)}),
		logsOK, WithTable(defaultTbl))

	RunCase(t, S, "collateral Deployment phoenix-web edited", 1,
		[]string{"Deployment phoenix-web in ledger was edited"},
		Changed(solved, map[string]any{"ledger/deployments/phoenix-web": deployCollateral("phoenix-web", "ledger", 3, 1, true)}),
		logsOK, WithTable(defaultTbl))

	RunCase(t, S, "collateral Deployment wren-registry edited", 1,
		[]string{"Deployment wren-registry in wren was edited"},
		Changed(solved, map[string]any{"wren/deployments/wren-registry": deployCollateral("wren-registry", "wren", 3, 1, true)}),
		logsOK, WithTable(defaultTbl))
}

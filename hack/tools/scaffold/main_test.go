package main

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func setupFakeRepo(t *testing.T) string {
	t.Helper()
	root := t.TempDir()

	write := func(rel, content string) {
		t.Helper()
		full := filepath.Join(root, rel)
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	write("spec/scenario-format.md", "# spec\n")
	write("scenarios/k8s/existing/demo/cluster.yaml", "# Old comment\nkind: Cluster\n")
	write("scenarios/k8s/existing/demo/manifests/chaos-mesh/00-crd.yaml", "apiVersion: v1\n")

	// Linux assets.
	write(".claude/skills/new-linux-scenario/assets/scenario.yaml", "id: __ID__\ntitle: __TITLE__\ntype: fix\n# TODO\n")
	write(".claude/skills/new-linux-scenario/assets/Dockerfile", "FROM debian\n# __SVC__\n")
	write(".claude/skills/new-linux-scenario/assets/service", "#!/usr/bin/env bash\necho __SVC_ENV__\n")
	for _, s := range []string{"setup.sh", "check.sh", "solution.sh", "setup-ctf.sh", "check-ctf.sh", "solution-ctf.sh"} {
		write(".claude/skills/new-linux-scenario/assets/"+s, "#!/usr/bin/env bash\n# __ID__ __TOPIC__ __NAME__ TODO\n")
	}

	// K8s assets.
	write(".claude/skills/new-k8s-scenario/assets/scenario.yaml", "id: __ID__\ntitle: __TITLE__\ntype: fix\ntime_limit: 20m\n# TODO\n")
	write(".claude/skills/new-k8s-scenario/assets/00-namespace.yaml", "name: __NS__\n")
	write(".claude/skills/new-k8s-scenario/assets/10-app.yaml", "app: __APP__\n")
	write(".claude/skills/new-k8s-scenario/assets/20-client.yaml", "client: __APP__\n")
	for _, s := range []string{"setup.sh", "check.sh", "solution.sh", "setup-ctf.sh", "check-ctf.sh", "solution-ctf.sh"} {
		write(".claude/skills/new-k8s-scenario/assets/"+s, "#!/usr/bin/env bash\n# __ID__ __NS__ TODO\n")
	}

	return root
}

func TestScaffoldLinuxAndCTF(t *testing.T) {
	t.Parallel()
	root := setupFakeRepo(t)

	var out, errBuf bytes.Buffer
	code := run([]string{"linux", "files", "disk-full", "phoenix-log", "Disk full", "--ctf"}, root, &out, &errBuf)
	if code != 0 {
		t.Fatalf("got exit %d, stderr: %s", code, errBuf.String())
	}

	specBytes, err := os.ReadFile(filepath.Join(root, "scenarios/linux/files/disk-full/scenario.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(specBytes), "type: ctf") || !strings.Contains(string(specBytes), "id: linux/files/disk-full") {
		t.Fatalf("unexpected scenario.yaml:\n%s", specBytes)
	}

	svcBytes, err := os.ReadFile(filepath.Join(root, "scenarios/linux/files/disk-full/phoenix-log"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(svcBytes), "PHOENIX_LOG_INSTANCE") {
		t.Fatalf("unexpected service file:\n%s", svcBytes)
	}

	// Refuses to overwrite.
	out.Reset()
	errBuf.Reset()
	if code := run([]string{"linux", "files", "disk-full", "phoenix-log"}, root, &out, &errBuf); code != 1 {
		t.Fatalf("expected exit 1 on existing dir, got %d", code)
	}
}

func TestScaffoldK8sTaskAndChaosMesh(t *testing.T) {
	t.Parallel()
	root := setupFakeRepo(t)

	var out, errBuf bytes.Buffer
	code := run([]string{"k8s", "networking", "broken-svc", "phoenix-api", "ledger", "Broken service", "--task", "--chaos-mesh"}, root, &out, &errBuf)
	if code != 0 {
		t.Fatalf("got exit %d, stderr: %s", code, errBuf.String())
	}

	dir := filepath.Join(root, "scenarios/k8s/networking/broken-svc")
	specBytes, err := os.ReadFile(filepath.Join(dir, "scenario.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(specBytes), "type: task") || !strings.Contains(string(specBytes), "time_limit: 12m") {
		t.Fatalf("unexpected scenario.yaml:\n%s", specBytes)
	}

	clusterBytes, err := os.ReadFile(filepath.Join(dir, "cluster.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(clusterBytes), "# Single-node kind cluster for k8s/networking/broken-svc.") {
		t.Fatalf("unexpected cluster.yaml:\n%s", clusterBytes)
	}

	if _, err := os.Stat(filepath.Join(dir, "manifests/chaos-mesh/00-crd.yaml")); err != nil {
		t.Fatalf("expected vendored chaos-mesh to be copied: %v", err)
	}
}

func TestScaffoldValidationErrors(t *testing.T) {
	t.Parallel()
	root := setupFakeRepo(t)

	cases := [][]string{
		nil,
		{"unknown"},
		{"linux", "only-two"},
		{"k8s", "only", "three", "args"},
		{"linux", "BAD_SLUG", "name", "svc"},
		{"k8s", "net", "name", "app", "ns", "--ctf", "--task"},
	}
	for _, args := range cases {
		var out, errBuf bytes.Buffer
		if code := run(args, root, &out, &errBuf); code != 2 {
			t.Errorf("args %v: got exit %d, want 2", args, code)
		}
	}

	var out, errBuf bytes.Buffer
	if code := run([]string{"linux", "a", "b", "c"}, t.TempDir(), &out, &errBuf); code != 2 {
		t.Errorf("outside repo: got exit %d, want 2", code)
	}
}

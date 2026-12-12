package scenario

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const goodYAML = `spec_version: 1
id: linux/process/runaway-logger
title: The log that would not stop
description: A background process keeps growing a log file. Stop it without deleting the file.
track: linux
topic: process
level: intermediate
time_limit: 20m
type: fix
hints:
  - Find who holds the file open.
  - Look at the parent process.
privileges: []
`

const goodK8sYAML = `spec_version: 1
id: k8s/rbac/forbidden-settings
title: Forbidden settings
description: A pod cannot read the ConfigMap it needs because its ServiceAccount lacks permission.
track: k8s
topic: rbac
level: intermediate
time_limit: 25m
type: fix
hints:
  - Read the pod log.
`

// writeScenario creates root/<id> with the given scenario.yaml and the
// standard files for its track, returning the directory.
func writeScenario(t *testing.T, root, id, yamlText string, extra ...string) string {
	t.Helper()
	dir := filepath.Join(root, filepath.FromSlash(id))
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	files := []string{FileSetup, FileCheck, FileSolution}
	if strings.HasPrefix(id, "k8s/") {
		files = append(files, FileCluster)
		if err := os.MkdirAll(filepath.Join(dir, DirManifests), 0o755); err != nil {
			t.Fatal(err)
		}
	} else {
		files = append(files, FileDocker)
	}
	files = append(files, extra...)
	for _, f := range files {
		if err := os.WriteFile(filepath.Join(dir, f), []byte("#!/usr/bin/env bash\nexit 0\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(dir, FileSpec), []byte(yamlText), 0o644); err != nil {
		t.Fatal(err)
	}
	return dir
}

func TestLoadValid(t *testing.T) {
	root := t.TempDir()
	dir := writeScenario(t, root, "linux/process/runaway-logger", goodYAML)
	spec, err := Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	if spec.Name() != "runaway-logger" || spec.Duration() != 20*time.Minute || len(spec.PrivilegeList()) != 0 {
		t.Errorf("spec = %+v", spec)
	}
	if spec.Dir != dir {
		t.Errorf("Dir = %q, want %q", spec.Dir, dir)
	}
	if data, err := spec.Script(FileCheck); err != nil || !strings.HasPrefix(string(data), "#!") {
		t.Errorf("Script = %q, %v", data, err)
	}

	k8s := writeScenario(t, root, "k8s/rbac/forbidden-settings", goodK8sYAML)
	if _, err := Load(k8s); err != nil {
		t.Errorf("k8s scenario: %v", err)
	}
}

func TestTaskTypeLoads(t *testing.T) {
	root := t.TempDir()
	dir := writeScenario(t, root, "linux/process/runaway-logger", strings.Replace(goodYAML, "type: fix", "type: task", 1))
	spec, err := Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	if spec.Type != TypeTask {
		t.Errorf("Type = %q", spec.Type)
	}
}

const goodGuidedYAML = `spec_version: 1
id: linux/process/runaway-logger
title: Guided first triage
description: Walk through inspecting a host, stopping a runaway worker, and verifying the service is healthy.
track: linux
topic: process
level: beginner
time_limit: 15m
type: guided
steps:
  - title: Find the runaway worker
    prompt: Inspect the running processes and find the worker pegging the host.
  - title: Stop the runaway worker
    prompt: Terminate the runaway worker while keeping the healthy service running.
hints:
  - Use ps aux to inspect running processes.
`

func TestGuidedTypeLoads(t *testing.T) {
	root := t.TempDir()
	dir := writeScenario(t, root, "linux/process/runaway-logger", goodGuidedYAML)
	spec, err := Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	if spec.Type != TypeGuided {
		t.Errorf("Type = %q, want %q", spec.Type, TypeGuided)
	}
	if len(spec.Steps) != 2 {
		t.Fatalf("len(Steps) = %d, want 2", len(spec.Steps))
	}
	if spec.Steps[0].Title != "Find the runaway worker" {
		t.Errorf("Steps[0].Title = %q", spec.Steps[0].Title)
	}
}

func TestExamTags(t *testing.T) {
	root := t.TempDir()
	dir := writeScenario(t, root, "linux/process/runaway-logger", goodYAML+"exams: [cka/troubleshooting, ckne/observability, cka/storage]\n")
	spec, err := Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(spec.PracticeFor("cka"), ","); got != "troubleshooting,storage" {
		t.Errorf("PracticeFor(cka) = %q", got)
	}
	if got := spec.PracticeFor("cks"); len(got) != 0 {
		t.Errorf("PracticeFor(cks) = %v", got)
	}
}

func TestLoadRejects(t *testing.T) {
	replace := func(old, new string) string { return strings.Replace(goodYAML, old, new, 1) }
	tests := []struct {
		name string
		yaml string
		want string
	}{
		{"unknown field", goodYAML + "author: me\n", "field author not found"},
		{"spec_version", replace("spec_version: 1", "spec_version: 2"), "spec_version"},
		{"bad id", replace("id: linux/process/runaway-logger", "id: Linux/process/runaway_logger"), "id"},
		{"track mismatch", replace("track: linux", "track: k8s"), "track"},
		{"topic mismatch", replace("topic: process", "topic: files"), "topic"},
		{"title short", replace("title: The log that would not stop", "title: Hi"), "title"},
		{"description short", replace("description: A background process keeps growing a log file. Stop it without deleting the file.", "description: Short."), "description"},
		{"level", replace("level: intermediate", "level: expert"), "level"},
		{"time_limit seconds", replace("time_limit: 20m", "time_limit: 90s"), "time_limit"},
		{"time_limit too short", replace("time_limit: 20m", "time_limit: 2m"), "between"},
		{"time_limit too long", replace("time_limit: 20m", "time_limit: 5h"), "between"},
		{"type unknown", replace("type: fix", "type: quiz"), "type"},
		{"guided without steps", replace("type: fix", "type: guided"), "steps must have 2-8"},
		{"guided one step", replace("type: fix", "type: guided\nsteps:\n  - title: Only one\n    prompt: This guided scenario only has one step."), "steps must have 2-8"},
		{"guided nine steps", replace("type: fix", "type: guided\nsteps:\n"+strings.Repeat("  - title: Step title\n    prompt: Do this guided walkthrough step now.\n", 9)), "steps must have 2-8"},
		{"guided short step title", strings.Replace(goodGuidedYAML, "title: Find the runaway worker", "title: Hi", 1), "step 1 title"},
		{"guided short step prompt", strings.Replace(goodGuidedYAML, "prompt: Inspect the running processes and find the worker pegging the host.", "prompt: Short.", 1), "step 1 prompt"},
		{"fix with steps", goodYAML + "steps:\n  - title: Step one\n    prompt: Should not be allowed on fix scenarios.\n  - title: Step two\n    prompt: Still not allowed on fix scenarios.\n", "only allowed for guided"},
		{"no hints", replace("hints:\n  - Find who holds the file open.\n  - Look at the parent process.\n", "hints: []\n"), "hints"},
		{"blank hint", replace("  - Look at the parent process.", `  - "   "`), "hint 2"},
		{"unknown privilege", replace("privileges: []", "privileges: [sys-admin]"), "privileges"},
		{"duplicate privilege", replace("privileges: []", "privileges: [network, network]"), "twice"},
		{"unknown exam", goodYAML + "exams: [rhcsa/storage]\n", "unknown exam"},
		{"unknown exam domain", goodYAML + "exams: [cka/observability]\n", "has no domain"},
		{"exam without domain", goodYAML + "exams: [cka]\n", "must look like"},
		{"duplicate exam", goodYAML + "exams: [cka/storage, cka/storage]\n", "twice"},
	}
	root := t.TempDir()
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			dir := writeScenario(t, filepath.Join(root, strings.ReplaceAll(tc.name, " ", "-")), "linux/process/runaway-logger", tc.yaml)
			_, err := Load(dir)
			if err == nil {
				t.Fatalf("Load accepted %s", tc.name)
			}
			if !strings.Contains(err.Error(), tc.want) {
				t.Errorf("error %q does not mention %q", err, tc.want)
			}
		})
	}

	t.Run("k8s with privileges", func(t *testing.T) {
		dir := writeScenario(t, filepath.Join(root, "k8s-priv"), "k8s/rbac/forbidden-settings", goodK8sYAML+"privileges: [network]\n")
		if _, err := Load(dir); err == nil || !strings.Contains(err.Error(), "k8s track") {
			t.Errorf("Load = %v", err)
		}
	})
	t.Run("directory mismatch", func(t *testing.T) {
		dir := writeScenario(t, filepath.Join(root, "dirmismatch"), "linux/process/other-name", goodYAML)
		if _, err := Load(dir); err == nil || !strings.Contains(err.Error(), "directory path") {
			t.Errorf("Load = %v", err)
		}
	})
	t.Run("missing files", func(t *testing.T) {
		dir := writeScenario(t, filepath.Join(root, "missing"), "linux/process/runaway-logger", goodYAML)
		os.Remove(filepath.Join(dir, FileSolution))
		os.Remove(filepath.Join(dir, FileDocker))
		os.WriteFile(filepath.Join(dir, FileCheck), nil, 0o755)
		_, err := Load(dir)
		if err == nil {
			t.Fatal("Load accepted missing files")
		}
		for _, want := range []string{"solution.sh is missing", "Dockerfile is missing", "check.sh is empty"} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("error %q does not mention %q", err, want)
			}
		}
	})
	t.Run("k8s missing manifests", func(t *testing.T) {
		dir := writeScenario(t, filepath.Join(root, "k8s-nomanifests"), "k8s/rbac/forbidden-settings", goodK8sYAML)
		os.RemoveAll(filepath.Join(dir, DirManifests))
		if _, err := Load(dir); err == nil || !strings.Contains(err.Error(), "manifests/") {
			t.Errorf("Load = %v", err)
		}
	})
	t.Run("no scenario.yaml", func(t *testing.T) {
		if _, err := Load(t.TempDir()); err == nil {
			t.Error("Load accepted an empty directory")
		}
	})
}

func TestDiscoverAndFind(t *testing.T) {
	root := t.TempDir()
	writeScenario(t, root, "linux/process/runaway-logger", goodYAML)
	writeScenario(t, root, "k8s/rbac/forbidden-settings", goodK8sYAML)
	writeScenario(t, root, "linux/disk/broken-one", strings.Replace(strings.Replace(goodYAML, "linux/process/runaway-logger", "linux/disk/broken-one", 1), "level: intermediate", "level: wizard", 1))

	specs, err := Discover(root)
	if err == nil || !strings.Contains(err.Error(), "broken-one") {
		t.Errorf("Discover error = %v, want the broken scenario reported", err)
	}
	if len(specs) != 2 || specs[0].ID != "k8s/rbac/forbidden-settings" || specs[1].ID != "linux/process/runaway-logger" {
		t.Errorf("Discover specs = %v", specs)
	}

	for _, ref := range []string{"linux/process/runaway-logger", "process/runaway-logger", "runaway-logger", filepath.Join(root, "linux", "process", "runaway-logger")} {
		spec, err := Find(root, ref)
		if err != nil || spec.ID != "linux/process/runaway-logger" {
			t.Errorf("Find(%q) = %v, %v", ref, spec, err)
		}
	}
	if _, err := Find(root, "nope"); err == nil || !strings.Contains(err.Error(), "run 'sev list' to see all scenarios") {
		t.Errorf("Find(nope) = %v", err)
	}
	if _, err := Find(root, "broken-one"); err == nil || !strings.Contains(err.Error(), "level") {
		t.Errorf("Find(broken-one) = %v, want its validation error", err)
	}
	if _, err := Find(root, ""); err == nil {
		t.Error("Find(\"\") succeeded")
	}
	if _, err := Find(t.TempDir(), "runaway-logger"); err == nil || !strings.Contains(err.Error(), "no scenarios") {
		t.Errorf("Find in empty root = %v", err)
	}

	writeScenario(t, root, "k8s/process/runaway-logger", strings.Replace(strings.Replace(goodK8sYAML, "k8s/rbac/forbidden-settings", "k8s/process/runaway-logger", 1), "topic: rbac", "topic: process", 1))
	if _, err := Find(root, "runaway-logger"); err == nil || !strings.Contains(err.Error(), "ambiguous") {
		t.Errorf("Find(ambiguous) = %v", err)
	}
	if spec, err := Find(root, "process/runaway-logger"); err == nil || spec != nil {
		t.Errorf("Find(topic/name ambiguous) = %v, %v", spec, err)
	}
}

func TestFindSuggestions(t *testing.T) {
	root := t.TempDir()
	ids := []string{
		"linux/process/runaway-logger",
		"linux/process/zombie-reaper",
		"linux/network/broken-dns",
		"k8s/rbac/forbidden-settings",
		"k8s/workloads/stuck-rollout",
		"k8s/workloads/crash-loop",
		"k8s/workloads/oom-killed",
		"k8s/workloads/probe-fail",
		"k8s/workloads/sidecar-stuck",
		"k8s/workloads/init-blocked",
	}
	for _, id := range ids {
		parts := strings.Split(id, "/")
		base := goodYAML
		if parts[0] == "k8s" {
			base = goodK8sYAML
		}
		y := strings.Replace(base, "id: linux/process/runaway-logger", "id: "+id, 1)
		y = strings.Replace(y, "id: k8s/rbac/forbidden-settings", "id: "+id, 1)
		y = strings.Replace(y, "topic: process", "topic: "+parts[1], 1)
		y = strings.Replace(y, "topic: rbac", "topic: "+parts[1], 1)
		writeScenario(t, root, id, y)
	}

	t.Run("typo suggests closest match", func(t *testing.T) {
		_, err := Find(root, "runaway-loger")
		if err == nil {
			t.Fatal("expected error for typo")
		}
		msg := err.Error()
		if !strings.Contains(msg, "did you mean:") {
			t.Errorf("expected 'did you mean:', got: %s", msg)
		}
		if !strings.Contains(msg, "linux/process/runaway-logger") {
			t.Errorf("expected linux/process/runaway-logger suggestion, got: %s", msg)
		}
		if !strings.Contains(msg, "run 'sev list' to see all scenarios") {
			t.Errorf("expected sev list hint, got: %s", msg)
		}
		if strings.Contains(msg, "k8s/workloads/init-blocked") {
			t.Errorf("should not dump unrelated scenarios, got: %s", msg)
		}
	})

	t.Run("substring caps at 5 suggestions", func(t *testing.T) {
		_, err := Find(root, "workloads")
		if err == nil {
			t.Fatal("expected error")
		}
		msg := err.Error()
		lines := strings.Split(msg, "\n")
		// Header + up to 5 indented suggestions + footer
		indented := 0
		for _, l := range lines {
			if strings.HasPrefix(l, "  ") {
				indented++
			}
		}
		if indented != 5 {
			t.Errorf("got %d suggestions, want 5:\n%s", indented, msg)
		}
	})

	t.Run("unrelated query gives concise hint", func(t *testing.T) {
		_, err := Find(root, "zzzzzz")
		if err == nil {
			t.Fatal("expected error")
		}
		msg := err.Error()
		if strings.Contains(msg, "did you mean:") {
			t.Errorf("unexpected suggestions for unrelated query: %s", msg)
		}
		if !strings.Contains(msg, "run 'sev list' to see all scenarios") {
			t.Errorf("missing sev list hint: %s", msg)
		}
	})
}

func TestLoadVMRuntime(t *testing.T) {
	root := t.TempDir()

	writeVM := func(t *testing.T, id, body string) string {
		t.Helper()
		dir := filepath.Join(root, filepath.FromSlash(id))
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, FileSpec), []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
		for _, f := range []string{FileSetup, FileCheck, FileSolution} {
			if err := os.WriteFile(filepath.Join(dir, f), []byte("#!/usr/bin/env bash\n"), 0o755); err != nil {
				t.Fatal(err)
			}
		}
		return dir
	}

	t.Run("valid linux vm without Dockerfile", func(t *testing.T) {
		y := strings.Replace(goodYAML, "privileges: []", "privileges:\n  - root", 1) +
			"runtime: vm\nvm:\n  cpus: 2\n  memory: 2GiB\n  disk: 10GiB\n  extra_disks:\n    - name: ledger-data\n      size: 2GiB\n"
		y = strings.Replace(y, "linux/process/runaway-logger", "linux/systemd/vm-ok", 1)
		y = strings.Replace(y, "topic: process", "topic: systemd", 1)
		dir := writeVM(t, "linux/systemd/vm-ok", y)
		spec, err := Load(dir)
		if err != nil {
			t.Fatalf("Load valid linux vm: %v", err)
		}
		if spec.EffectiveRuntime() != RuntimeVM {
			t.Errorf("EffectiveRuntime = %q, want vm", spec.EffectiveRuntime())
		}
	})

	t.Run("valid k8s vm with privileges and no cluster.yaml", func(t *testing.T) {
		y := goodK8sYAML + "runtime: vm\nprivileges:\n  - root\n  - network\n"
		y = strings.Replace(y, "k8s/rbac/forbidden-settings", "k8s/upgrades/vm-kubeadm", 1)
		y = strings.Replace(y, "topic: rbac", "topic: upgrades", 1)
		dir := writeVM(t, "k8s/upgrades/vm-kubeadm", y)
		spec, err := Load(dir)
		if err != nil {
			t.Fatalf("Load valid k8s vm: %v", err)
		}
		if spec.EffectiveRuntime() != RuntimeVM {
			t.Errorf("EffectiveRuntime = %q, want vm", spec.EffectiveRuntime())
		}
	})

	cases := []struct {
		name  string
		id    string
		extra string
		want  string
	}{
		{"bad runtime", "linux/process/bad-rt", "runtime: rocket\n", "runtime must be one of"},
		{"linux with kind", "linux/process/bad-kind", "runtime: kind\n", "not valid on track"},
		{"vm block on docker", "linux/process/vm-on-docker", "vm:\n  cpus: 2\n", "only allowed when runtime is vm"},
		{"vm cpus too high", "linux/process/bad-cpus", "runtime: vm\nvm:\n  cpus: 8\n", "vm.cpus"},
		{"vm memory bad", "linux/process/bad-mem", "runtime: vm\nvm:\n  memory: 8GiB\n", "vm.memory"},
		{"vm disk bad", "linux/process/bad-disk", "runtime: vm\nvm:\n  disk: 2GiB\n", "vm.disk"},
		{"duplicate extra disk", "linux/process/dup-disk", "runtime: vm\nvm:\n  extra_disks:\n    - name: data-a\n      size: 2GiB\n    - name: data-a\n      size: 2GiB\n", "duplicate disk name"},
		{"bad extra disk name and size", "linux/process/bad-extra", "runtime: vm\nvm:\n  extra_disks:\n    - name: X\n      size: 50GiB\n", "vm.extra_disks"},
		{"too many extra disks", "linux/process/many-disks", "runtime: vm\nvm:\n  extra_disks:\n    - name: d1\n      size: 1GiB\n    - name: d2\n      size: 1GiB\n    - name: d3\n      size: 1GiB\n    - name: d4\n      size: 1GiB\n    - name: d5\n      size: 1GiB\n", "at most 4"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			y := strings.Replace(goodYAML, "linux/process/runaway-logger", tc.id, 1) + tc.extra
			dir := writeVM(t, tc.id, y)
			if _, err := Load(dir); err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Errorf("Load(%s) = %v, want substring %q", tc.name, err, tc.want)
			}
		})
	}

	t.Run("k8s with docker runtime rejected", func(t *testing.T) {
		y := strings.Replace(goodK8sYAML, "k8s/rbac/forbidden-settings", "k8s/rbac/bad-docker", 1) + "runtime: docker\n"
		dir := writeVM(t, "k8s/rbac/bad-docker", y)
		if _, err := Load(dir); err == nil || !strings.Contains(err.Error(), "not valid on track") {
			t.Errorf("Load(k8s+docker) = %v", err)
		}
	})
}

package main

import (
	"bytes"
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/thiha-min-thant/sevzero/internal/scenario"
)

// A real checkout, because the question is what git reports: committed
// changes, edits that are not committed yet, and files git has never seen.
func TestAffectedSince(t *testing.T) {
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("git is not installed")
	}
	top := t.TempDir()
	run := func(args ...string) {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", top, "-c", "user.name=t", "-c", "user.email=t@example.com",
			"-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main"}, args...)...)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, out)
		}
	}
	write := func(name, content string) {
		t.Helper()
		path := filepath.Join(top, filepath.FromSlash(name))
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	ids := []string{"k8s/gateway/edge", "k8s/workloads/plain", "linux/disk/full"}
	var specs []*scenario.Spec
	for _, id := range ids {
		write("scenarios/"+id+"/setup.sh", "#!/usr/bin/env bash\n")
		write("scenarios/"+id+"/check.sh", "#!/usr/bin/env bash\n")
		specs = append(specs, &scenario.Spec{ID: id, Dir: filepath.Join(top, "scenarios", filepath.FromSlash(id))})
	}
	write("scenarios/k8s/gateway/edge/setup.sh", "ADDON=\"$SEV_SCENARIO_DIR/../../_addons/gateway-api\"\n")
	write("scenarios/k8s/_addons/gateway-api/install.sh", "install_gateway_api() { :; }\n")
	write("README.md", "# lab\n")
	write("go.mod", "module lab\n")
	write(".gitignore", "bin/\n")
	run("init", "-q")
	run("add", "-A")
	run("commit", "-q", "-m", "first")

	var stderr bytes.Buffer
	a := &app{opts: &options{scenariosDir: filepath.Join(top, "scenarios")}, out: &bytes.Buffer{}, err: &stderr}
	since := func(rev string) []string {
		t.Helper()
		stderr.Reset()
		got, err := a.affectedSince(context.Background(), rev, specs)
		if err != nil {
			t.Fatalf("affectedSince(%s): %v", rev, err)
		}
		var out []string
		for _, s := range got {
			out = append(out, s.ID)
		}
		return out
	}

	if got := since("HEAD"); got != nil {
		t.Errorf("a clean tree selects %v", got)
	}
	if !strings.Contains(stderr.String(), "nothing to validate") {
		t.Errorf("a clean tree was not explained: %q", stderr.String())
	}

	// Not committed, and not even known to git: both count. What is ignored
	// (the built binary) does not.
	write("README.md", "# lab\n\nmore\n")
	write("scenarios/linux/disk/full/check.sh", "#!/usr/bin/env bash\nexit 1\n")
	write("scenarios/k8s/workloads/plain/manifests/new.yaml", "kind: ConfigMap\n")
	write("bin/sev", "binary")
	if got, want := since("HEAD"), []string{"k8s/workloads/plain", "linux/disk/full"}; !reflect.DeepEqual(got, want) {
		t.Errorf("uncommitted and untracked changes select %v, want %v", got, want)
	}
	if !strings.Contains(stderr.String(), "linux/disk/full: its own files changed") || !strings.Contains(stderr.String(), "2 of 3 scenario(s)") {
		t.Errorf("the plan was not explained: %q", stderr.String())
	}

	run("add", "-A")
	run("commit", "-q", "-m", "second")
	if got := since("HEAD"); got != nil {
		t.Errorf("after the commit, HEAD selects %v", got)
	}
	if got, want := since("HEAD~1"), []string{"k8s/workloads/plain", "linux/disk/full"}; !reflect.DeepEqual(got, want) {
		t.Errorf("the last commit selects %v, want %v", got, want)
	}

	// The add-on selects the scenario that installs it; go.mod, everything.
	write("scenarios/k8s/_addons/gateway-api/install.sh", "install_gateway_api() { true; }\n")
	if got, want := since("HEAD"), []string{"k8s/gateway/edge"}; !reflect.DeepEqual(got, want) {
		t.Errorf("an add-on change selects %v, want %v", got, want)
	}
	write("go.mod", "module lab\n\ngo 1.24\n")
	if got := since("HEAD"); !reflect.DeepEqual(got, ids) {
		t.Errorf("a go.mod change selects %v, want %v", got, ids)
	}

	for _, rev := range []string{"no-such-branch", "--output=/tmp/x", ""} {
		if _, err := a.affectedSince(context.Background(), rev, specs); err == nil {
			t.Errorf("revision %q was accepted", rev)
		}
	}
	outside := &app{opts: &options{scenariosDir: t.TempDir()}, out: &bytes.Buffer{}, err: &bytes.Buffer{}}
	if _, err := outside.affectedSince(context.Background(), "HEAD", nil); err == nil {
		t.Error("a directory outside any checkout was accepted")
	}
}

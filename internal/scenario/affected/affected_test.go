package affected

import (
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

var repo = []Scenario{
	{ID: "k8s/gateway/certificate-next-door", Addons: []string{"gateway-api"}},
	{ID: "k8s/gateway/paths-and-headers", Addons: []string{"gateway-api"}},
	{ID: "k8s/networking/observed-drop", Addons: []string{"cilium"}},
	{ID: "k8s/workloads/stuck-rollout"},
	{ID: "linux/disk/full-var"},
	{ID: "linux/process/runaway-logger"},
}

var everyID = []string{
	"k8s/gateway/certificate-next-door", "k8s/gateway/paths-and-headers", "k8s/networking/observed-drop",
	"k8s/workloads/stuck-rollout", "linux/disk/full-var", "linux/process/runaway-logger",
}

func TestSelect(t *testing.T) {
	tests := []struct {
		name    string
		changed []string
		all     bool
		ids     []string
		reason  string // a line that must be among the reasons, or ""
	}{
		{
			name:    "nothing changed",
			changed: nil,
		},
		{
			name:    "one file of one scenario",
			changed: []string{"scenarios/k8s/workloads/stuck-rollout/check.sh"},
			ids:     []string{"k8s/workloads/stuck-rollout"},
			reason:  "k8s/workloads/stuck-rollout: its own files changed",
		},
		{
			name: "several files of two scenarios, in any depth",
			changed: []string{
				"scenarios/linux/disk/full-var/Dockerfile",
				"scenarios/k8s/workloads/stuck-rollout/manifests/10-phoenix-api.yaml",
				"scenarios/k8s/workloads/stuck-rollout/setup.sh",
				"scenarios/linux/disk/full-var/files/etc/logrotate.conf",
			},
			ids: []string{"k8s/workloads/stuck-rollout", "linux/disk/full-var"},
		},
		{
			name:    "a scenario's own Markdown still counts: it is one validation",
			changed: []string{"scenarios/linux/disk/full-var/NOTES.md"},
			ids:     []string{"linux/disk/full-var"},
		},
		{
			name:    "a removed scenario leaves nothing to validate",
			changed: []string{"scenarios/k8s/workloads/gone/check.sh", "scenarios/k8s/workloads/gone/scenario.yaml"},
			reason:  "k8s/workloads/gone: no longer a scenario, nothing to validate",
		},
		{
			name:    "an add-on selects the scenarios that install it, and no others",
			changed: []string{"scenarios/k8s/_addons/gateway-api/20-nginx-gateway-fabric.yaml"},
			ids:     []string{"k8s/gateway/certificate-next-door", "k8s/gateway/paths-and-headers"},
			reason:  "k8s/gateway/paths-and-headers: it installs the add-on gateway-api, which changed",
		},
		{
			name:    "an add-on's README is documentation",
			changed: []string{"scenarios/k8s/_addons/cilium/README.md"},
		},
		{
			name:    "an add-on nobody installs",
			changed: []string{"scenarios/k8s/_addons/falco/install.sh"},
		},
		{
			name:    "an add-on of another track with the same name selects nothing here",
			changed: []string{"scenarios/linux/_addons/cilium/install.sh"},
		},
		{
			name:    "a file a track shares in a way the rules do not know selects the track",
			changed: []string{"scenarios/k8s/_shared/wait.sh"},
			ids: []string{"k8s/gateway/certificate-next-door", "k8s/gateway/paths-and-headers",
				"k8s/networking/observed-drop", "k8s/workloads/stuck-rollout"},
			reason: "every k8s scenario: scenarios/k8s/_shared/wait.sh is not inside one scenario or add-on",
		},
		{
			name:    "a file beside the scenarios of a topic selects the track",
			changed: []string{"scenarios/linux/disk/common.env"},
			ids:     []string{"linux/disk/full-var", "linux/process/runaway-logger"},
		},
		{
			name:    "a file directly under the root selects everything",
			changed: []string{"scenarios/versions.env"},
			all:     true,
			ids:     everyID,
		},
		{
			name:    "a note beside the scenarios selects nothing",
			changed: []string{"scenarios/README.md", "scenarios/k8s/README.md", "scenarios/k8s/gateway/README.md"},
		},
		{
			name: "what people, linters and the quiz read selects nothing",
			changed: []string{
				"README.md", "CLAUDE.md", "CONTRIBUTING.md", "SECURITY.md", "LICENSE", ".gitignore", "Makefile",
				"docs/exam-coverage.md", "docs/img/flow.svg", "quizzes/kcna.yaml", "spec/scenario.schema.json",
				"spec/scenario-format.md", ".claude/skills/new-k8s-scenario/assets/check.sh",
			},
		},
		{
			name: "an author's tools select nothing, their Go module included",
			changed: []string{
				"hack/offline-checks/bin/kubectl", "hack/offline-checks/tests/test_two_and_two.py",
				"hack/offline-checks/jp/main.go", "hack/offline-checks/jp/go.mod", "hack/quiz/add.py",
			},
		},
		{
			name: "factory metadata and prompts select nothing",
			changed: []string{
				".factory/metrics.jsonl",
				".factory/prompts/retro.md",
			},
		},
		{
			name:    "Go code selects everything, whatever it is for",
			changed: []string{"internal/quiz/quiz.go"},
			all:     true,
			ids:     everyID,
			reason:  "every scenario: internal/quiz/quiz.go can change how every scenario runs",
		},
		{
			name:    "so do a test file, the module files and the workflow",
			changed: []string{"internal/policy/policy_test.go", "go.mod", "go.sum", ".github/workflows/ci.yml"},
			all:     true,
			ids:     everyID,
			reason:  "every scenario: internal/policy/policy_test.go can change how every scenario runs (and 3 more such paths)",
		},
		{
			name:    "and a path nobody thought of",
			changed: []string{"tools/render/main.py"},
			all:     true,
			ids:     everyID,
		},
		{
			name:    "a directory that only starts like the root is not the root",
			changed: []string{"scenarios-archive/k8s/workloads/stuck-rollout/check.sh"},
			all:     true,
			ids:     everyID,
		},
		{
			name: "documentation beside a scenario does not widen the plan",
			changed: []string{"README.md", "docs/exam-coverage.md", "quizzes/kcsa.yaml",
				"scenarios/k8s/networking/observed-drop/check.sh"},
			ids: []string{"k8s/networking/observed-drop"},
		},
		{
			name:    "everything stays everything beside a narrower change",
			changed: []string{"scenarios/linux/disk/full-var/check.sh", "cmd/sev/validate.go"},
			all:     true,
			ids:     everyID,
			reason:  "linux/disk/full-var: its own files changed",
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := Select(tt.changed, "scenarios", repo)
			if got.All != tt.all {
				t.Errorf("All = %v, want %v", got.All, tt.all)
			}
			if !reflect.DeepEqual(got.IDs, tt.ids) {
				t.Errorf("IDs = %v, want %v", got.IDs, tt.ids)
			}
			if tt.reason != "" && !containsLine(got.Reasons, tt.reason) {
				t.Errorf("Reasons = %q, want a line %q", got.Reasons, tt.reason)
			}
			if len(got.IDs) == 0 && len(tt.changed) > 0 && tt.reason == "" && len(got.Reasons) != 0 {
				t.Errorf("Reasons = %q for a change that selects nothing and removes nothing", got.Reasons)
			}
		})
	}
}

func TestSelectTakesTheRootAsGiven(t *testing.T) {
	for _, root := range []string{"labs/scenarios", "labs/scenarios/", "/labs/scenarios"} {
		got := Select([]string{"labs/scenarios/linux/disk/full-var/check.sh", "./labs/scenarios/k8s/workloads/stuck-rollout/check.sh"}, root, repo)
		want := []string{"k8s/workloads/stuck-rollout", "linux/disk/full-var"}
		if got.All || !reflect.DeepEqual(got.IDs, want) {
			t.Errorf("root %q: All = %v, IDs = %v, want %v", root, got.All, got.IDs, want)
		}
	}
	// With another root, the default one is a path like any other.
	if got := Select([]string{"scenarios/linux/disk/full-var/check.sh"}, "labs/scenarios", repo); !got.All {
		t.Errorf("a path outside the root selected %v, want everything", got.IDs)
	}
}

func TestAddonsOf(t *testing.T) {
	dir := t.TempDir()
	write := func(name, content string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(filepath.Join(dir, name)), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write("setup.sh", `ADDON="$SEV_SCENARIO_DIR/../../_addons/gateway-api"
. "$ADDON/install.sh"
CILIUM="$SEV_SCENARIO_DIR/../../_addons/cilium"   # twice is once
. "$SEV_SCENARIO_DIR/../../_addons/cilium/install.sh"
`)
	write("check.sh", "# the add-on is collateral: scenarios/k8s/_addons/gateway-api/README.md\n")
	write("manifests/note.sh", "../../_addons/not-a-script-of-the-scenario\n")
	write("scenario.yaml", "description: mentions _addons/only-in-prose\n")

	got, err := AddonsOf(dir)
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"cilium", "gateway-api"}; !reflect.DeepEqual(got, want) {
		t.Errorf("AddonsOf = %v, want %v", got, want)
	}

	empty, err := AddonsOf(t.TempDir())
	if err != nil || len(empty) != 0 {
		t.Errorf("AddonsOf(empty directory) = %v, %v", empty, err)
	}
}

// The rules name directories of this repository. A rule for a directory
// that was renamed would be dead, and its new name would select everything
// on every documentation change without anyone noticing why.
func TestInertPathsExist(t *testing.T) {
	top := filepath.Join("..", "..", "..")
	if _, err := os.Stat(filepath.Join(top, "go.mod")); err != nil {
		t.Skip("not in the repository's tree")
	}
	for _, dir := range inertDirs {
		if info, err := os.Stat(filepath.Join(top, strings.TrimSuffix(dir, "/"))); err != nil || !info.IsDir() {
			t.Errorf("inert directory %s does not exist at the top of the repository", dir)
		}
	}
	for file := range inertFiles {
		if _, err := os.Stat(filepath.Join(top, file)); err != nil {
			t.Errorf("inert file %s does not exist at the top of the repository", file)
		}
	}
}

// AddonsOf finds an add-on's users by the way their scripts spell its path.
// Checked against the repository itself: an add-on no scenario names that
// way is either unused or installed in a way a change to it would not
// re-validate.
func TestRepositoryAddonsHaveUsers(t *testing.T) {
	root := filepath.Join("..", "..", "..", "scenarios")
	addons, _ := filepath.Glob(filepath.Join(root, "*", AddonsDir, "*"))
	if len(addons) == 0 {
		t.Skip("no add-ons in reach of this test")
	}
	for _, addon := range addons {
		if info, err := os.Stat(addon); err != nil || !info.IsDir() {
			continue
		}
		track := filepath.Dir(filepath.Dir(addon))
		name := filepath.Base(addon)
		scenarios, _ := filepath.Glob(filepath.Join(track, "*", "*", "scenario.yaml"))
		users := 0
		for _, spec := range scenarios {
			uses, err := AddonsOf(filepath.Dir(spec))
			if err != nil {
				t.Fatal(err)
			}
			for _, u := range uses {
				if u == name {
					users++
				}
			}
		}
		if users == 0 {
			t.Errorf("no scenario under %s names the add-on as %s/%s in its scripts", track, AddonsDir, name)
		}
	}
}

func containsLine(lines []string, want string) bool {
	for _, l := range lines {
		if l == want {
			return true
		}
	}
	return false
}

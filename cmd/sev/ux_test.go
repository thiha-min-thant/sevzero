package main

import (
	"bytes"
	"path/filepath"
	"runtime/debug"
	"strings"
	"testing"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func newTestAppWithMissingAssets(t *testing.T) (*app, *bytes.Buffer) {
	t.Helper()
	missing := filepath.Join(t.TempDir(), "missing")
	var out bytes.Buffer
	a := &app{
		opts: &options{
			scenariosDir: filepath.Join(missing, "scenarios"),
			quizzesDir:   filepath.Join(missing, "quizzes"),
			home:         t.TempDir(),
		},
		out: &out,
		err: &out,
		in:  strings.NewReader(""),
	}
	return a, &out
}

func TestOutsideCheckoutErrors(t *testing.T) {
	t.Run("list missing scenarios", func(t *testing.T) {
		a, _ := newTestAppWithMissingAssets(t)
		cmd := newListCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		err := cmd.Execute()
		if err == nil || !strings.Contains(err.Error(), "SEV_SCENARIOS") {
			t.Fatalf("list err = %v, want missing scenarios dir hint", err)
		}
	})

	t.Run("start missing scenarios", func(t *testing.T) {
		a, _ := newTestAppWithMissingAssets(t)
		cmd := newStartCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"runaway-logger"})
		err := cmd.Execute()
		if err == nil || !strings.Contains(err.Error(), "SEV_SCENARIOS") {
			t.Fatalf("start err = %v, want missing scenarios dir hint", err)
		}
	})

	t.Run("exam all missing scenarios", func(t *testing.T) {
		a, out := newTestAppWithMissingAssets(t)
		cmd := newExamCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		err := cmd.Execute()
		if err == nil || !strings.Contains(err.Error(), "SEV_SCENARIOS") {
			t.Fatalf("exam err = %v, want missing scenarios dir hint (out=%q)", err, out.String())
		}
		if strings.Contains(out.String(), "0/0") {
			t.Fatalf("exam should not print 0/0 when outside checkout: %s", out.String())
		}
	})

	t.Run("exam cka missing scenarios", func(t *testing.T) {
		a, _ := newTestAppWithMissingAssets(t)
		cmd := newExamCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"cka"})
		err := cmd.Execute()
		if err == nil || !strings.Contains(err.Error(), "SEV_SCENARIOS") {
			t.Fatalf("exam cka err = %v, want missing scenarios dir hint", err)
		}
	})

	t.Run("exam kcna missing quizzes", func(t *testing.T) {
		a, _ := newTestAppWithMissingAssets(t)
		cmd := newExamCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"kcna"})
		err := cmd.Execute()
		if err == nil || !strings.Contains(err.Error(), "SEV_QUIZZES") {
			t.Fatalf("exam kcna err = %v, want missing quizzes dir hint", err)
		}
	})

	t.Run("quiz kcna missing quizzes dir", func(t *testing.T) {
		a, _ := newTestAppWithMissingAssets(t)
		cmd := newQuizCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"kcna"})
		err := cmd.Execute()
		if err == nil || !strings.Contains(err.Error(), "SEV_QUIZZES") {
			t.Fatalf("quiz kcna err = %v, want missing quizzes dir hint", err)
		}
		if strings.Contains(err.Error(), "no question bank") {
			t.Fatalf("quiz kcna should report missing quizzes dir, not missing bank: %v", err)
		}
	})

	t.Run("quiz cka reports hands-on format", func(t *testing.T) {
		a, _ := newTestAppWithMissingAssets(t)
		cmd := newQuizCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"cka"})
		err := cmd.Execute()
		if err == nil || !strings.Contains(err.Error(), "hands-on") || !strings.Contains(err.Error(), "sev list --exam cka") {
			t.Fatalf("quiz cka err = %v, want hands-on exam error", err)
		}
	})

	t.Run("mock cka missing scenarios does not blame sitting length", func(t *testing.T) {
		a, _ := newTestAppWithMissingAssets(t)
		err := runMockCmd(a, "cka")
		if err == nil || !strings.Contains(err.Error(), "SEV_SCENARIOS") {
			t.Fatalf("mock cka err = %v, want missing scenarios dir hint", err)
		}
		if strings.Contains(err.Error(), "fits a sitting") {
			t.Fatalf("mock cka should not blame sitting length: %v", err)
		}
	})

	t.Run("mock kcna missing quizzes", func(t *testing.T) {
		a, _ := newTestAppWithMissingAssets(t)
		err := runMockCmd(a, "kcna")
		if err == nil || !strings.Contains(err.Error(), "SEV_QUIZZES") {
			t.Fatalf("mock kcna err = %v, want missing quizzes dir hint", err)
		}
	})
}

func TestResolveVersion(t *testing.T) {
	tests := []struct {
		name       string
		configured string
		bi         *debug.BuildInfo
		ok         bool
		want       string
	}{
		{
			name:       "ldflags version takes precedence",
			configured: "v1.2.3",
			bi:         &debug.BuildInfo{Main: debug.Module{Version: "v0.0.1"}},
			ok:         true,
			want:       "v1.2.3",
		},
		{
			name:       "go install tagged version",
			configured: "dev",
			bi:         &debug.BuildInfo{Main: debug.Module{Version: "v0.4.2"}},
			ok:         true,
			want:       "v0.4.2",
		},
		{
			name:       "go build in clean git checkout",
			configured: "dev",
			bi: &debug.BuildInfo{
				Main: debug.Module{Version: "(devel)"},
				Settings: []debug.BuildSetting{
					{Key: "vcs.revision", Value: "9128bd71234567890abcdef"},
					{Key: "vcs.modified", Value: "false"},
				},
			},
			ok:   true,
			want: "dev-9128bd7",
		},
		{
			name:       "go build in dirty git checkout",
			configured: "dev",
			bi: &debug.BuildInfo{
				Main: debug.Module{Version: "(devel)"},
				Settings: []debug.BuildSetting{
					{Key: "vcs.revision", Value: "9128bd71234567890abcdef"},
					{Key: "vcs.modified", Value: "true"},
				},
			},
			ok:   true,
			want: "dev-9128bd7-dirty",
		},
		{
			name:       "missing build info falls back to dev",
			configured: "dev",
			bi:         nil,
			ok:         false,
			want:       "dev",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got := resolveVersion(tc.configured, func() (*debug.BuildInfo, bool) {
				return tc.bi, tc.ok
			})
			if got != tc.want {
				t.Errorf("resolveVersion() = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestRootHelpGroupsAndMentions(t *testing.T) {
	root := newRootCmd()
	var out bytes.Buffer
	root.SetOut(&out)
	root.SetErr(&out)
	root.SetArgs([]string{"--help"})
	if err := root.Execute(); err != nil {
		t.Fatalf("root --help failed: %v", err)
	}
	got := out.String()
	for _, want := range []string{"Lab:", "Exams:", "Tools:", "sev doctor", "sev mock"} {
		if !strings.Contains(got, want) {
			t.Errorf("root --help missing %q\ngot:\n%s", want, got)
		}
	}
}

func TestShellCompletions(t *testing.T) {
	scenariosDir := t.TempDir()
	homeDir := t.TempDir()
	writeTestScenario(t, scenariosDir, "linux/process/runaway-logger", "15m", nil, false)
	writeTestScenario(t, scenariosDir, "k8s/rbac/forbidden-settings", "15m", []string{"cka/troubleshooting"}, false)

	store := session.NewStore(homeDir)
	sess, err := store.Create("linux/process/runaway-logger", scenario.TrackLinux, 15*time.Minute)
	if err != nil {
		t.Fatal(err)
	}

	runComplete := func(args ...string) string {
		t.Helper()
		root := newRootCmd()
		var out bytes.Buffer
		root.SetOut(&out)
		root.SetErr(&out)
		fullArgs := append([]string{"--scenarios", scenariosDir, "--home", homeDir, "__complete"}, args...)
		root.SetArgs(fullArgs)
		if err := root.Execute(); err != nil {
			t.Fatalf("__complete %v failed: %v", args, err)
		}
		return out.String()
	}

	t.Run("start scenario completion", func(t *testing.T) {
		got := runComplete("start", "")
		if !strings.Contains(got, "linux/process/runaway-logger") || !strings.Contains(got, "k8s/rbac/forbidden-settings") {
			t.Errorf("start completion = %q", got)
		}
	})

	t.Run("validate scenario completion filtered", func(t *testing.T) {
		got := runComplete("validate", "k8s/")
		if !strings.Contains(got, "k8s/rbac/forbidden-settings") || strings.Contains(got, "linux/process/runaway-logger") {
			t.Errorf("validate completion = %q", got)
		}
	})

	t.Run("exam completion", func(t *testing.T) {
		got := runComplete("exam", "")
		for _, id := range []string{"kcna", "kcsa", "cka", "ckad", "cks", "ckne", "lfcs"} {
			if !strings.Contains(got, id+"\t") {
				t.Errorf("exam completion missing %s: %q", id, got)
			}
		}
	})

	t.Run("quiz completion lists multiple-choice exams", func(t *testing.T) {
		got := runComplete("quiz", "")
		if !strings.Contains(got, "kcna\t") || !strings.Contains(got, "kcsa\t") {
			t.Errorf("quiz completion missing kcna/kcsa: %q", got)
		}
		if strings.Contains(got, "cka\t") {
			t.Errorf("quiz completion should not suggest hands-on exam cka: %q", got)
		}
	})

	t.Run("mock completion", func(t *testing.T) {
		got := runComplete("mock", "ck")
		for _, id := range []string{"cka", "ckad", "cks", "ckne"} {
			if !strings.Contains(got, id+"\t") {
				t.Errorf("mock completion missing %s: %q", id, got)
			}
		}
	})

	t.Run("list --exam flag completion", func(t *testing.T) {
		got := runComplete("list", "--exam", "")
		if !strings.Contains(got, "cka\t") || !strings.Contains(got, "kcna\t") {
			t.Errorf("list --exam completion = %q", got)
		}
	})

	for _, sub := range []string{"shell", "check", "hint", "stop"} {
		t.Run(sub+" --session flag completion", func(t *testing.T) {
			got := runComplete(sub, "--session", "")
			if !strings.Contains(got, sess.ID+"\tlinux/process/runaway-logger") {
				t.Errorf("%s --session completion = %q, want %s", sub, got, sess.ID)
			}
		})
	}
}

package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/runtime"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

// fakeValidateRuntime drives validate.Run deterministically without Docker.
type fakeValidateRuntime struct {
	fakeRuntime
	startErr   error
	checkCalls int
	checkPass  []bool // sequence of Pass results for successive Check calls
	nodeShell  []string
}

func (f *fakeValidateRuntime) Start(ctx context.Context, spec *scenario.Spec, sess *session.Session) error {
	if f.startErr != nil {
		return f.startErr
	}
	return f.fakeRuntime.Start(ctx, spec, sess)
}

func (f *fakeValidateRuntime) Check(_ context.Context, _ *scenario.Spec, _ *session.Session, _ runtime.CheckOptions) (runtime.CheckResult, error) {
	idx := f.checkCalls
	f.checkCalls++
	if idx < len(f.checkPass) && f.checkPass[idx] {
		return runtime.CheckResult{Passed: true, Output: "ok\n"}, nil
	}
	return runtime.CheckResult{Passed: false, Output: "FAIL: still broken\n"}, nil
}

func (f *fakeValidateRuntime) NodeShell(_ context.Context, _ *session.Session, node string, _ io.Writer) error {
	f.nodeShell = append(f.nodeShell, node)
	return nil
}

func TestValidateCommand(t *testing.T) {
	t.Run("argument validation errors", func(t *testing.T) {
		scenariosDir := t.TempDir()
		tests := []struct {
			name    string
			args    []string
			wantErr string
		}{
			{
				name:    "no target flags or args",
				args:    nil,
				wantErr: "pass exactly one of",
			},
			{
				name:    "both --all and --since",
				args:    []string{"--all", "--since", "HEAD"},
				wantErr: "pass exactly one of",
			},
			{
				name:    "all on empty scenarios dir",
				args:    []string{"--all"},
				wantErr: "no scenarios under",
			},
		}
		for _, tc := range tests {
			t.Run(tc.name, func(t *testing.T) {
				var out bytes.Buffer
				a := &app{
					opts: &options{scenariosDir: scenariosDir, quizzesDir: t.TempDir(), home: t.TempDir()},
					out:  &out,
					err:  &out,
				}
				cmd := newValidateCmd(a)
				cmd.SilenceUsage = true
				cmd.SilenceErrors = true
				cmd.SetArgs(tc.args)
				err := cmd.Execute()
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("validate %v err = %v, want %q", tc.args, err, tc.wantErr)
				}
			})
		}
	})

	t.Run("all --list prints ids and flags broken scenarios", func(t *testing.T) {
		scenariosDir := t.TempDir()
		writeTestScenario(t, scenariosDir, "linux/process/runaway-logger", "15m", nil, false)

		var out bytes.Buffer
		a := &app{
			opts: &options{scenariosDir: scenariosDir, quizzesDir: t.TempDir(), home: t.TempDir()},
			out:  &out,
			err:  &out,
		}
		cmd := newValidateCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"--all", "--list"})
		if err := cmd.Execute(); err != nil {
			t.Fatalf("validate --all --list err = %v", err)
		}
		if strings.TrimSpace(out.String()) != "linux/process/runaway-logger" {
			t.Errorf("got %q", out.String())
		}

		// Add a broken scenario.yaml so Discover reports an error.
		brokenDir := filepath.Join(scenariosDir, "linux", "broken", "bad")
		if err := os.MkdirAll(brokenDir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(brokenDir, "scenario.yaml"), []byte("not: [valid"), 0o644); err != nil {
			t.Fatal(err)
		}

		out.Reset()
		cmd = newValidateCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"--all", "--list"})
		err := cmd.Execute()
		var ee *exitError
		if !errors.As(err, &ee) || ee.code != exitCodeFail {
			t.Fatalf("validate --all --list with broken scenario err = %v, want exitCodeFail", err)
		}
	})

	t.Run("single scenario pass, fail, runtime error, and start error", func(t *testing.T) {
		scenariosDir := t.TempDir()
		writeTestScenario(t, scenariosDir, "linux/process/runaway-logger", "15m", nil, false)

		// Pass: first check fails, solution runs, second check passes.
		var out bytes.Buffer
		rtPass := &fakeValidateRuntime{checkPass: []bool{false, true}}
		a := &app{
			opts: &options{scenariosDir: scenariosDir, quizzesDir: t.TempDir(), home: t.TempDir()},
			out:  &out,
			err:  &out,
			runtimeFactory: func(_ context.Context, _ string) (runtime.Runtime, func(), error) {
				return rtPass, func() {}, nil
			},
		}
		cmd := newValidateCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"linux/process/runaway-logger"})
		if err := cmd.Execute(); err != nil {
			t.Fatalf("validate pass err = %v\nout:\n%s", err, out.String())
		}
		if !strings.Contains(out.String(), "PASS linux/process/runaway-logger") || !strings.Contains(out.String(), "1 scenario(s) validated") {
			t.Errorf("unexpected pass output:\n%s", out.String())
		}

		// Fail: first check passes prematurely -> validate.ErrFailed.
		out.Reset()
		rtFail := &fakeValidateRuntime{checkPass: []bool{true}}
		a.runtimeFactory = func(_ context.Context, _ string) (runtime.Runtime, func(), error) {
			return rtFail, func() {}, nil
		}
		cmd = newValidateCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"linux/process/runaway-logger"})
		err := cmd.Execute()
		var ee *exitError
		if !errors.As(err, &ee) || ee.code != exitCodeFail {
			t.Fatalf("validate fail err = %v, want exitCodeFail", err)
		}
		if !strings.Contains(out.String(), "FAIL linux/process/runaway-logger") {
			t.Errorf("unexpected fail output:\n%s", out.String())
		}

		// Runtime start error is reported as validation failure with the underlying cause.
		out.Reset()
		rtStartErr := &fakeValidateRuntime{startErr: errors.New("boom")}
		a.runtimeFactory = func(_ context.Context, _ string) (runtime.Runtime, func(), error) {
			return rtStartErr, func() {}, nil
		}
		cmd = newValidateCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"linux/process/runaway-logger"})
		err = cmd.Execute()
		if !errors.As(err, &ee) || ee.code != exitCodeFail || !strings.Contains(out.String(), "boom") {
			t.Fatalf("validate start err = %v, out = %q; want exitCodeFail with boom", err, out.String())
		}

		// runtimeFactory error.
		a.runtimeFactory = func(_ context.Context, _ string) (runtime.Runtime, func(), error) {
			return nil, nil, errors.New("no docker")
		}
		cmd = newValidateCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"linux/process/runaway-logger"})
		if err := cmd.Execute(); err == nil || !strings.Contains(err.Error(), "no docker") {
			t.Fatalf("validate runtime err = %v, want no docker", err)
		}
	})
}

func TestShellAndAppHelpers(t *testing.T) {
	t.Run("shell normal and --node on k8s session", func(t *testing.T) {
		scenariosDir := t.TempDir()
		homeDir := t.TempDir()
		writeTestScenario(t, scenariosDir, "k8s/rbac/forbidden-settings", "15m", []string{"cka/troubleshooting"}, false)

		st := session.NewStore(homeDir)
		sess, err := st.Create("k8s/rbac/forbidden-settings", scenario.TrackK8s, 15*time.Minute)
		if err != nil {
			t.Fatal(err)
		}

		rt := &fakeValidateRuntime{}
		var out bytes.Buffer
		a := &app{
			opts:  &options{scenariosDir: scenariosDir, quizzesDir: t.TempDir(), home: homeDir},
			out:   &out,
			err:   &out,
			in:    strings.NewReader(""),
			clock: func() time.Time { return sess.StartedAt.Add(20 * time.Minute) }, // expired -> exercises spec0()
			runtimeFactory: func(_ context.Context, _ string) (runtime.Runtime, func(), error) {
				return rt, func() {}, nil
			},
		}

		// Regular shell on expired session.
		cmd := newShellCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"forbidden-settings"})
		if err := cmd.Execute(); err != nil {
			t.Fatalf("shell err = %v", err)
		}
		if len(rt.shelled) != 1 || !strings.Contains(out.String(), "The time limit (15m00s) has passed") {
			t.Errorf("shell output = %q, shelled = %v", out.String(), rt.shelled)
		}

		// --node shell on NodeSheller runtime.
		out.Reset()
		cmd = newShellCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"--node", "control-plane"})
		if err := cmd.Execute(); err != nil {
			t.Fatalf("shell --node err = %v", err)
		}
		if len(rt.nodeShell) != 1 || rt.nodeShell[0] != "control-plane" {
			t.Errorf("nodeShell = %v, want [control-plane]", rt.nodeShell)
		}

		// --node shell on runtime that does not implement NodeSheller.
		a.runtimeFactory = func(_ context.Context, _ string) (runtime.Runtime, func(), error) {
			return &fakeRuntime{}, func() {}, nil
		}
		cmd = newShellCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		cmd.SetArgs([]string{"--node", "worker"})
		if err := cmd.Execute(); err == nil || !strings.Contains(err.Error(), "Kubernetes sessions") {
			t.Fatalf("shell --node non-NodeSheller err = %v", err)
		}
	})

	t.Run("attachShell detach hints for all scenario types and printBrief variants", func(t *testing.T) {
		homeDir := t.TempDir()
		st := session.NewStore(homeDir)
		sess, err := st.Create("linux/process/demo", scenario.TrackLinux, 10*time.Minute)
		if err != nil {
			t.Fatal(err)
		}

		for _, tc := range []struct {
			typ        string
			track      string
			privs      []string
			wantBrief  string
			wantDetach string
		}{
			{scenario.TypeCTF, scenario.TrackLinux, []string{"root"}, "capture-the-flag", "--flag"},
			{scenario.TypeTask, scenario.TrackK8s, nil, "build task", "grades what you built"},
			{scenario.TypeGuided, scenario.TrackLinux, nil, "guided walkthrough", "checks step progress"},
			{scenario.TypeFix, scenario.TrackLinux, nil, "Extra privileges requested by this scenario: none", "grades it"},
		} {
			var out, errBuf bytes.Buffer
			a := &app{
				opts:  &options{home: homeDir},
				out:   &out,
				err:   &errBuf,
				clock: func() time.Time { return sess.StartedAt.Add(time.Minute) },
			}
			spec := &scenario.Spec{
				ID:          "linux/process/demo",
				Title:       "Demo",
				Track:       tc.track,
				Level:       "easy",
				TimeLimit:   "10m",
				Type:        tc.typ,
				Privileges:  tc.privs,
				Description: "Demo description",
				Steps:       []scenario.Step{{Title: "s1", Prompt: "do it"}},
			}
			a.printBrief(spec)
			if !strings.Contains(out.String(), tc.wantBrief) {
				t.Errorf("printBrief(%s) missing %q:\n%s", tc.typ, tc.wantBrief, out.String())
			}
			if err := a.attachShell(spec, sess, func(io.Writer) error { return nil }); err != nil {
				t.Fatalf("attachShell(%s) err = %v", tc.typ, err)
			}
			if !strings.Contains(errBuf.String(), tc.wantDetach) {
				t.Errorf("attachShell(%s) missing %q:\n%s", tc.typ, tc.wantDetach, errBuf.String())
			}
		}
	})

	t.Run("confirm non-tty, non-dir asset paths, unknown track, scenarioFor, exitError, version", func(t *testing.T) {
		notADir := filepath.Join(t.TempDir(), "file")
		if err := os.WriteFile(notADir, []byte("x"), 0o600); err != nil {
			t.Fatal(err)
		}
		var out bytes.Buffer
		a := &app{
			opts: &options{scenariosDir: notADir, quizzesDir: notADir, home: t.TempDir()},
			out:  &out,
			err:  &out,
			in:   strings.NewReader("y\n"),
		}
		if _, err := a.confirm("Proceed?"); err == nil || !strings.Contains(err.Error(), "--yes") {
			t.Errorf("confirm(non-tty) = %v", err)
		}
		if err := a.requireScenariosDir(); err == nil || !strings.Contains(err.Error(), "not a directory") {
			t.Errorf("requireScenariosDir(file) = %v", err)
		}
		if err := a.requireQuizzesDir(); err == nil || !strings.Contains(err.Error(), "not a directory") {
			t.Errorf("requireQuizzesDir(file) = %v", err)
		}
		if _, _, err := a.runtimeFor(context.Background(), "mars"); err == nil || !strings.Contains(err.Error(), "unknown track") {
			t.Errorf("runtimeFor(mars) = %v", err)
		}
		if _, err := a.scenarioFor(&session.Session{ID: "s1", ScenarioID: "linux/a/b"}); err == nil || !strings.Contains(err.Error(), "cannot be loaded now") {
			t.Errorf("scenarioFor(missing) = %v", err)
		}

		if got := (&exitError{code: 1, msg: "failed"}).Error(); got != "failed" {
			t.Errorf("exitError(msg) = %q", got)
		}
		if got := (&exitError{code: 2}).Error(); got != "" {
			t.Errorf("exitError(empty) = %q, want empty", got)
		}

		out.Reset()
		vcmd := newVersionCmd()
		vcmd.SetOut(&out)
		if err := vcmd.Execute(); err != nil {
			t.Fatalf("version err = %v", err)
		}
		if !strings.HasPrefix(out.String(), "sev ") {
			t.Errorf("version output = %q", out.String())
		}
	})
}

func TestMoreCompletionsAndDoctorEdgeCases(t *testing.T) {
	t.Run("active scenario and review completions plus second-arg suppression", func(t *testing.T) {
		scenariosDir := t.TempDir()
		homeDir := t.TempDir()
		writeTestScenario(t, scenariosDir, "linux/process/runaway-logger", "15m", nil, false)
		st := session.NewStore(homeDir)
		sess, err := st.Create("linux/process/runaway-logger", scenario.TrackLinux, 15*time.Minute)
		if err != nil {
			t.Fatal(err)
		}

		runComplete := func(args ...string) string {
			t.Helper()
			root := newRootCmd()
			var out bytes.Buffer
			root.SetOut(&out)
			root.SetErr(&out)
			root.SetArgs(append([]string{"--scenarios", scenariosDir, "--home", homeDir, "__complete"}, args...))
			if err := root.Execute(); err != nil {
				t.Fatalf("__complete %v err = %v", args, err)
			}
			return out.String()
		}

		if got := runComplete("shell", ""); !strings.Contains(got, "linux/process/runaway-logger\tsession "+sess.ID) {
			t.Errorf("shell completion = %q", got)
		}
		if got := runComplete("shell", "first", ""); strings.Contains(got, "runaway-logger") {
			t.Errorf("shell 2nd arg completion should be empty: %q", got)
		}
		if got := runComplete("review", ""); !strings.Contains(got, sess.ID+"\tlinux/process/runaway-logger (active)") {
			t.Errorf("review completion = %q", got)
		}
		if got := runComplete("review", "first", ""); strings.Contains(got, sess.ID) {
			t.Errorf("review 2nd arg completion should be empty: %q", got)
		}
		for _, sub := range []string{"start", "exam", "mock", "quiz"} {
			if got := runComplete(sub, "first", ""); strings.Contains(got, "\t") {
				t.Errorf("%s 2nd arg completion should be empty: %q", sub, got)
			}
		}
	})

	t.Run("doctor command wiring and helper edge cases", func(t *testing.T) {
		notADir := filepath.Join(t.TempDir(), "file")
		if err := os.WriteFile(notADir, []byte("x"), 0o600); err != nil {
			t.Fatal(err)
		}
		var out bytes.Buffer
		a := &app{
			opts: &options{scenariosDir: notADir, quizzesDir: notADir, home: t.TempDir()},
			out:  &out,
			err:  &out,
			doctorProbe: fakeDoctorProbe(
				map[string]string{
					"docker": "/usr/local/bin/docker",
					"bash":   "/bin/bash",
					"script": "/usr/bin/script",
				},
				map[string]struct {
					out string
					err error
				}{
					"docker info --format {{.NCPU}} {{.MemTotal}}": {out: "invalid"},
					"docker buildx version":                        {out: "buildx v1"},
				},
			),
		}
		cmd := newDoctorCmd(a)
		cmd.SilenceUsage = true
		cmd.SilenceErrors = true
		err := cmd.Execute()
		var ee *exitError
		if !errors.As(err, &ee) || ee.code != exitCodeFail {
			t.Fatalf("doctor err = %v, want exitCodeFail", err)
		}
		if !strings.Contains(out.String(), "is not a directory") {
			t.Errorf("doctor output missing not-a-directory:\n%s", out.String())
		}
		if got := firstNonEmptyLine("\n  \n\t\n", nil); got != "ok" {
			t.Errorf("firstNonEmptyLine(blank, nil) = %q, want ok", got)
		}
		if got := firstNonEmptyLine("   ", errors.New("err-msg")); got != "err-msg" {
			t.Errorf("firstNonEmptyLine(blank, err) = %q, want err-msg", got)
		}
		if _, _, ok := parseDockerInfo("onlyone"); ok {
			t.Error("parseDockerInfo(onlyone) = ok, want false")
		}
		if _, _, ok := parseDockerInfo("abc def"); ok {
			t.Error("parseDockerInfo(abc def) = ok, want false")
		}
	})
}
